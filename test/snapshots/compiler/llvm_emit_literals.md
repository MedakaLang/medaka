# META
source_lines=266
stages=DESUGAR,MARK
# SOURCE
-- Constants that cost no allocation at run time: string and 64-bit cells, constant
-- data cells, C strings, and the escaping their bytes need.

import backend.llvm_emit_boxes.{tagInt, boxFloat, u64CellTag, i64CellTag}
import backend.llvm_emit_calls.{symRef}
import backend.llvm_emit_globals.{emitGlobal, registerGlobal}
import backend.llvm_emit_state.{gapE, Emit}
import backend.llvm_emit_text.{scopeWord, generatedName}
import backend.llvm_emit_types.{LTy(..)}
import backend.llvm_symbol_names as LN
import backend.trmc_analysis.{lengthS}
import frontend.ast.{Lit(..)}
import support.ordmap.{omInsert, omLookup}
import support.util.{startsWith, u64HalvesHex}

-- The value of a constant the catalog files under `LlvmConstant`.
export
emitConstantVar : Emit -> String -> (String, LTy)
emitConstantVar e "pi" = (boxFloat e "3.141592653589793", LTFloat)
emitConstantVar e "e" = (boxFloat e "2.718281828459045", LTFloat)
emitConstantVar _ "intMaxBound" = ("9223372036854775807", LTInt)
emitConstantVar _ "intMinBound" = ("-9223372036854775807", LTInt)
emitConstantVar _ "charMinBound" = ("1", LTChar)
emitConstantVar _ "charMaxBound" = ("2228223", LTChar)
emitConstantVar _ name = panic ("llvm: no constant " ++ name)

export
emitLit : Emit -> Lit -> (String, LTy)
-- Tag boundary: n*2+1 overflows the emitter's own 63-bit Medaka Int when |n| >= 2^61.
-- For those literals, emit 64-bit shl+or instructions so tagging is done at full
-- i64 width by LLVM rather than in Medaka arithmetic (which would wrap).
-- tagSafeMax = 2^61 - 1 = 2305843009213693951: largest n where n*2+1 stays in range.
emitLit e (LInt n) =
  let tagSafeMax = 2305843009213693951
  if n >= -tagSafeMax - 1 && n <= tagSafeMax then
    (intToString (n * 2 + 1), LTInt)
  else
    (tagInt e (intToString n), LTInt)
emitLit _ (LBool b) = (if b then "3" else "1", LTBool)
-- a `U64` literal: its whole cell as a private module-scope constant, as a String
-- literal's is, so evaluating it allocates nothing.  A U64 cell is never written
-- after it is built, so one shared constant is sound, and Boehm ignores a pointer
-- outside its heap.  `u0x` is LLVM's unsigned hex integer syntax, which carries
-- the value above 2^63 that the emitter's own 63-bit `Int` cannot.
emitLit e (LU64 hi lo) = (emitCell64Lit e ".u64c" u64CellTag hi lo, LTU64)
-- an `I64` literal: the same constant cell under the I64 header, the halves
-- being its two's complement pattern.
emitLit e (LI64 hi lo) = (emitCell64Lit e ".i64c" i64CellTag hi lo, LTI64)
-- a Float literal read as a word: its cell as a module-scope constant, as a U64
-- literal's is, one a scope.
emitLit e (LFloat f) =
  let init = "{ i64, double } { i64 2, double \{floatBitsHex f} }"
  let key = constCellKey e init
  match omLookup key !e.dictConstCache
    Some gid => ("ptrtoint (ptr @" ++ symRef e gid ++ " to i64)", LTFloat)
    None =>
      let gid = generatedName e LN.GenFloat ""
      registerGlobal e False gid "{ i64, double }"
      emitGlobal e "@\{gid} = private unnamed_addr constant \{init}"
      noteStaticCell e gid 2
      e.dictConstCache := omInsert key gid !e.dictConstCache
      ("ptrtoint (ptr @" ++ symRef e gid ++ " to i64)", LTFloat)
-- a String literal: emit the ENTIRE boxed String
-- cell — header, byte_len, cached cp_count and the NUL-terminated UTF-8 bytes — as
-- a single private module-scope compile-time constant global, and yield
-- `ptrtoint (ptr @.strc.<id> to i64)`.  Nothing runs at run time: no @mdk_str_lit
-- call, no alloc, no memcpy (RUNTIME-DESIGN.md §4 gives the cell layout).  Bytes
-- are escaped one-per-`\HH` so the LLVM `c"…"` constant is byte-faithful.
-- Deduplicated per scope: a literal already minted in this scope (same `constCellKey`)
-- reuses its global and mints nothing, so the many `""`/`", "` sites in one module
-- share one cell instead of one `@.strc` apiece.
emitLit e (LString s) =
  let key = constCellKey e s
  match omLookup key !e.strLitCache
    Some cachedGid =>
      ("ptrtoint (ptr @" ++ symRef e cachedGid ++ " to i64)", LTStr)
    None =>
      let bytes = strBytes s
      let n = lengthS bytes
      let cpc = arrayLength (stringToChars s)
      let gid = generatedName e LN.GenString ""
      let ty = "{ i64, i64, i64, [\{intToString (n + 1)} x i8] }"
      registerGlobal e False gid ty
      emitGlobal
        e
        "@\{gid} = private unnamed_addr constant \{ty} { i64 1, i64 \{intToString n}, i64 \{intToString cpc}, [\{intToString (n + 1)} x i8] c\"\{escBytes bytes}\\00\" }"
      noteStaticCell e gid (3 + (n + 8) / 8)
      e.strLitCache := omInsert key gid !e.strLitCache
      ("ptrtoint (ptr @" ++ symRef e gid ++ " to i64)", LTStr)
emitLit _ (LChar c) =
  let cp = charCode (arrayGetUnsafe 0 (stringToChars c))
  (intToString (cp * 2 + 1), LTChar)
emitLit _ LUnit = ("1", LTUnit)
emitLit e _ = gapE e "non-Int/Float/Bool/String/Char/Unit literal"

-- a 64-bit cell constant under header `tag`, as a word.
emitCell64Lit : Emit -> String -> Int -> Int -> Int -> String
emitCell64Lit e prefix tag hi lo =
  let family = if prefix == ".u64c" then LN.GenU64 else LN.GenI64
  let gid = generatedName e family ""
  registerGlobal e False gid "{ i64, i64 }"
  emitGlobal
    e
    "@\{gid} = private unnamed_addr constant { i64, i64 } { i64 \{intToString tag}, i64 u0x\{u64HalvesHex hi lo} }"
  noteStaticCell e gid 2
  "ptrtoint (ptr @" ++ symRef e gid ++ " to i64)"

-- the raw UTF-8 bytes of a string literal, in order.  `stringToChars` yields the
-- source codepoints; `utf8Bytes` re-encodes each to its UTF-8 byte sequence, so the
-- emitted global is byte-faithful to the source whatever the codepoints' width.
export
strBytes : String -> List Int
strBytes s = strBytesGo (stringToChars s) 0

strBytesGo : Array Char -> Int -> List Int
strBytesGo cs i
  | i >= arrayLength cs = []
  | otherwise =
    utf8Bytes (charCode (arrayGetUnsafe i cs)) ++ strBytesGo cs (i + 1)

-- encode one Unicode codepoint to its UTF-8 bytes (0..255).  The bit fields are
-- disjoint, so `or` is `+` and the masks are `% 64`; no bitwise primitive needed.
utf8Bytes : Int -> List Int
utf8Bytes cp
  | cp < 128 = [cp]
  | cp < 2048 = [192 + cp / 64, 128 + cp % 64]
  | cp < 65536 = [224 + cp / 4096, 128 + cp / 64 % 64, 128 + cp % 64]
  | otherwise = [
    240 + cp / 262144,
    128 + cp / 4096 % 64,
    128 + cp / 64 % 64,
    128 + cp % 64,
  ]

-- escape a byte list for an LLVM `c"…"` constant: EVERY byte as `\HH` (uppercase
-- hex).  Always valid (no quoting edge cases) and exact — the constant's declared
-- length is the byte count, and every source byte contributes exactly one `\HH`
-- escape to the constant, so declared length and emitted bytes cannot drift.
-- (Both callers are `emitGlobal` compile-time constants; nothing copies at run
-- time.)
export
escBytes : List Int -> String
escBytes bytes = stringConcat (map (b => arrayGetUnsafe b byteEscapes) bytes)

-- The escape of each byte value, built once.  A constant is then one
-- concatenation of shared strings; appending each escape to the escaped rest
-- copies about 3 * n * n / 2 bytes for a constant of n, and a package's
-- interface text is one constant of some 270,000.  Every caller passes the
-- bytes of a string, so each index is below 256.
byteEscapes : Array String
byteEscapes = arrayMakeWith 256 (b => "\\" ++ hex2 b)

hex2 : Int -> String
hex2 b = hexDigit (b / 16) ++ hexDigit (b % 16)

-- Uppercase `A`-`F`, matching LLVM's own textual convention for `\HH` string
-- escapes.  The WAT emitter's `hexDigitW` (backend/wasm_emit_literals.mdk) is the same
-- function over lowercase and stays separate on purpose: both grammars accept
-- either case and assemble to identical bytes, but `wasm-tools print`
-- normalizes escapes to lowercase, so only lowercase keeps emitted WAT equal to
-- its own round-trip.  One shared case would therefore have to be lowercase,
-- which would rewrite every `\HH` escape in the emitted LLVM IR text for no
-- semantic gain.
hexDigit : Int -> String
hexDigit d
  | d < 10 = intToString d
  | d == 10 = "A"
  | d == 11 = "B"
  | d == 12 = "C"
  | d == 13 = "D"
  | d == 14 = "E"
  | otherwise = "F"

-- LLVM `double` hex literal of a host Float's exact 64-bit pattern.  floatToBytes64
-- gives 8 big-endian bytes (byte 0 = MSB), so their concatenated hex IS the i64 bit
-- pattern — the form LLVM requires to spell a NaN double constant.
export
floatBitsHex : Float -> String
floatBitsHex f = "0x" ++ bytesHexBE (floatToBytes64 f) 0

bytesHexBE : Array Int -> Int -> String
bytesHexBE arr i =
  if i >= arrayLength arr then
    ""
  else
    hex2 (arrayGetUnsafe i arr) ++ bytesHexBE arr (i + 1)

-- A NUL-terminated byte string's array type and its private constant.
cStringConstant : String -> (String, String)
cStringConstant text =
  let (_, ty, constant) = cStringParts text
  (ty, constant)

-- The byte count of [text] (the NUL not counted), with its array type and
-- private constant.
export
cStringParts : String -> (Int, String, String)
cStringParts text =
  let bytes = strBytes text
  let ty = "[\{intToString (lengthS bytes + 1)} x i8]"
  (
    lengthS bytes,
    ty,
    "private unnamed_addr constant \{ty} c\"\{escBytes bytes}\\00\"",
  )

-- A dictionary cell whose every word is known when the program is compiled is one
-- `internal constant` global, so passing it allocates nothing.  Equal cells in one
-- scope share a global (`constCellKey`).

-- every dict word is a compile-time constant (not a runtime %register): a literal
-- tag, "0" (RNone), or a `ptrtoint`-of-global constant-expr (a nested const dict).
export
allConstWords : List String -> Bool
allConstWords [] = True
allConstWords (w :: rest) = not (startsWith "%" w) && allConstWords rest

constWordInits : List String -> String
constWordInits [] = ""
constWordInits (w :: rest) = ", i64 \{w}\{constWordInits rest}"

-- the same for a tuple, constructor or record cell, whose names are numbered apart
-- from the dictionaries'
export
emitConstDataCell : Emit -> Int -> List String -> String
emitConstDataCell e = emitConstCell e LN.GenDataCell

export
emitConstCell : Emit -> LN.GeneratedFamily -> Int -> List String -> String
emitConstCell e family headTag words =
  let n = lengthS words
  let ty = "[\{intToString (n + 1)} x i64]"
  let initBody = "\{ty} [i64 \{intToString headTag}\{constWordInits words}]"
  let key = constCellKey e "\{LN.familyTag family}|\{initBody}"
  match omLookup key !e.dictConstCache
    Some gname => "ptrtoint (ptr @" ++ symRef e gname ++ " to i64)"
    None =>
      let gname = generatedName e family ""
      registerGlobal e False gname ty
      emitGlobal e "@\{gname} = internal constant \{initBody}"
      noteStaticCell e gname (n + 1)
      e.dictConstCache := omInsert key gname !e.dictConstCache
      "ptrtoint (ptr @" ++ symRef e gname ++ " to i64)"

-- The key of a constant cell in its cache: the scope word, then the initializer.
-- The scope is in it because the global's name belongs to the scope that mints it: a
-- cell shared across modules would tie one module's text to another's.  `|` occurs
-- in no scope word (`private_mangle.safeChar`), so the two parts cannot run together.
export
constCellKey : Emit -> String -> String
constCellKey e initBody = "\{scopeWord e}|\{initBody}"

export
noteStaticCell : Emit -> String -> Int -> Unit
noteStaticCell e name words = match e.staticCells
  None => ()
  Some cells => cells := (name, words) :: !cells

export
emitCString : Emit -> String -> String
emitCString e text =
  let sym = generatedName e LN.GenCString ""
  let (ty, constant) = cStringConstant text
  registerGlobal e False sym ty
  emitGlobal e "@\{symRef e sym} = \{constant}"
  "@" ++ symRef e sym
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "tagInt" false) (mem "boxFloat" false) (mem "u64CellTag" false) (mem "i64CellTag" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "symRef" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "emitGlobal" false) (mem "registerGlobal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapE" false) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "scopeWord" false) (mem "generatedName" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false) (mem "u64HalvesHex" false))))
(DTypeSig true "emitConstantVar" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitConstantVar" ((PVar "e") (PLit (LString "pi"))) (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (ELit (LString "3.141592653589793"))) (EVar "LTFloat")))
(DFunDef false "emitConstantVar" ((PVar "e") (PLit (LString "e"))) (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (ELit (LString "2.718281828459045"))) (EVar "LTFloat")))
(DFunDef false "emitConstantVar" (PWild (PLit (LString "intMaxBound"))) (ETuple (ELit (LString "9223372036854775807")) (EVar "LTInt")))
(DFunDef false "emitConstantVar" (PWild (PLit (LString "intMinBound"))) (ETuple (ELit (LString "-9223372036854775807")) (EVar "LTInt")))
(DFunDef false "emitConstantVar" (PWild (PLit (LString "charMinBound"))) (ETuple (ELit (LString "1")) (EVar "LTChar")))
(DFunDef false "emitConstantVar" (PWild (PLit (LString "charMaxBound"))) (ETuple (ELit (LString "2228223")) (EVar "LTChar")))
(DFunDef false "emitConstantVar" (PWild (PVar "name")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: no constant ")) (EVar "name"))))
(DTypeSig true "emitLit" (TyFun (TyCon "Emit") (TyFun (TyCon "Lit") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitLit" ((PVar "e") (PCon "LInt" (PVar "n"))) (EBlock (DoLet false false (PVar "tagSafeMax") (ELit (LInt 2305843009213693951))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (EBinOp "-" (EUnOp "-" (EVar "tagSafeMax")) (ELit (LInt 1)))) (EBinOp "<=" (EVar "n") (EVar "tagSafeMax"))) (ETuple (EApp (EVar "intToString") (EBinOp "+" (EBinOp "*" (EVar "n") (ELit (LInt 2))) (ELit (LInt 1)))) (EVar "LTInt")) (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EApp (EVar "intToString") (EVar "n"))) (EVar "LTInt"))))))
(DFunDef false "emitLit" (PWild (PCon "LBool" (PVar "b"))) (ETuple (EIf (EVar "b") (ELit (LString "3")) (ELit (LString "1"))) (EVar "LTBool")))
(DFunDef false "emitLit" ((PVar "e") (PCon "LU64" (PVar "hi") (PVar "lo"))) (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "emitCell64Lit") (EVar "e")) (ELit (LString ".u64c"))) (EVar "u64CellTag")) (EVar "hi")) (EVar "lo")) (EVar "LTU64")))
(DFunDef false "emitLit" ((PVar "e") (PCon "LI64" (PVar "hi") (PVar "lo"))) (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "emitCell64Lit") (EVar "e")) (ELit (LString ".i64c"))) (EVar "i64CellTag")) (EVar "hi")) (EVar "lo")) (EVar "LTI64")))
(DFunDef false "emitLit" ((PVar "e") (PCon "LFloat" (PVar "f"))) (EBlock (DoLet false false (PVar "init") (EBinOp "++" (EBinOp "++" (ELit (LString "{ i64, double } { i64 2, double ")) (EApp (EVar "$core.display") (EApp (EVar "floatBitsHex") (EVar "f")))) (ELit (LString " }")))) (DoLet false false (PVar "key") (EApp (EApp (EVar "constCellKey") (EVar "e")) (EVar "init"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "e") "dictConstCache"))) (arm (PCon "Some" (PVar "gid")) () (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "gid"))) (ELit (LString " to i64)"))) (EVar "LTFloat"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "gid") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenFloat")) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "gid")) (ELit (LString "{ i64, double }")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "gid"))) (ELit (LString " = private unnamed_addr constant "))) (EApp (EVar "$core.display") (EVar "init"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "noteStaticCell") (EVar "e")) (EVar "gid")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "dictConstCache")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "gid")) (EUnOp "!" (EFieldAccess (EVar "e") "dictConstCache"))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "gid"))) (ELit (LString " to i64)"))) (EVar "LTFloat")))))))))
(DFunDef false "emitLit" ((PVar "e") (PCon "LString" (PVar "s"))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "constCellKey") (EVar "e")) (EVar "s"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "e") "strLitCache"))) (arm (PCon "Some" (PVar "cachedGid")) () (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "cachedGid"))) (ELit (LString " to i64)"))) (EVar "LTStr"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "strBytes") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "lengthS") (EVar "bytes"))) (DoLet false false (PVar "cpc") (EApp (EVar "arrayLength") (EApp (EVar "stringToChars") (EVar "s")))) (DoLet false false (PVar "gid") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenString")) (ELit (LString "")))) (DoLet false false (PVar "ty") (EBinOp "++" (EBinOp "++" (ELit (LString "{ i64, i64, i64, [")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (ELit (LString " x i8] }")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "gid")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "gid"))) (ELit (LString " = private unnamed_addr constant "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " { i64 1, i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "cpc")))) (ELit (LString ", ["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (ELit (LString " x i8] c\""))) (EApp (EVar "$core.display") (EApp (EVar "escBytes") (EVar "bytes")))) (ELit (LString "\\00\" }"))))) (DoExpr (EApp (EApp (EApp (EVar "noteStaticCell") (EVar "e")) (EVar "gid")) (EBinOp "+" (ELit (LInt 3)) (EBinOp "/" (EBinOp "+" (EVar "n") (ELit (LInt 8))) (ELit (LInt 8)))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "strLitCache")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "gid")) (EUnOp "!" (EFieldAccess (EVar "e") "strLitCache"))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "gid"))) (ELit (LString " to i64)"))) (EVar "LTStr")))))))))
(DFunDef false "emitLit" (PWild (PCon "LChar" (PVar "c"))) (EBlock (DoLet false false (PVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "c"))))) (DoExpr (ETuple (EApp (EVar "intToString") (EBinOp "+" (EBinOp "*" (EVar "cp") (ELit (LInt 2))) (ELit (LInt 1)))) (EVar "LTChar")))))
(DFunDef false "emitLit" (PWild (PCon "LUnit")) (ETuple (ELit (LString "1")) (EVar "LTUnit")))
(DFunDef false "emitLit" ((PVar "e") PWild) (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "non-Int/Float/Bool/String/Char/Unit literal"))))
(DTypeSig false "emitCell64Lit" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))))
(DFunDef false "emitCell64Lit" ((PVar "e") (PVar "prefix") (PVar "tag") (PVar "hi") (PVar "lo")) (EBlock (DoLet false false (PVar "family") (EIf (EBinOp "==" (EVar "prefix") (ELit (LString ".u64c"))) (EVar "LN.GenU64") (EVar "LN.GenI64"))) (DoLet false false (PVar "gid") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "family")) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "gid")) (ELit (LString "{ i64, i64 }")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "gid"))) (ELit (LString " = private unnamed_addr constant { i64, i64 } { i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "tag")))) (ELit (LString ", i64 u0x"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "u64HalvesHex") (EVar "hi")) (EVar "lo")))) (ELit (LString " }"))))) (DoExpr (EApp (EApp (EApp (EVar "noteStaticCell") (EVar "e")) (EVar "gid")) (ELit (LInt 2)))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "gid"))) (ELit (LString " to i64)"))))))
(DTypeSig true "strBytes" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "strBytes" ((PVar "s")) (EApp (EApp (EVar "strBytesGo") (EApp (EVar "stringToChars") (EVar "s"))) (ELit (LInt 0))))
(DTypeSig false "strBytesGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "strBytesGo" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EListLit) (EIf (EVar "otherwise") (EBinOp "++" (EApp (EVar "utf8Bytes") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EApp (EVar "strBytesGo") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "utf8Bytes" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "utf8Bytes" ((PVar "cp")) (EIf (EBinOp "<" (EVar "cp") (ELit (LInt 128))) (EListLit (EVar "cp")) (EIf (EBinOp "<" (EVar "cp") (ELit (LInt 2048))) (EListLit (EBinOp "+" (ELit (LInt 192)) (EBinOp "/" (EVar "cp") (ELit (LInt 64)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EVar "cp") (ELit (LInt 64))))) (EIf (EBinOp "<" (EVar "cp") (ELit (LInt 65536))) (EListLit (EBinOp "+" (ELit (LInt 224)) (EBinOp "/" (EVar "cp") (ELit (LInt 4096)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EBinOp "/" (EVar "cp") (ELit (LInt 64))) (ELit (LInt 64)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EVar "cp") (ELit (LInt 64))))) (EIf (EVar "otherwise") (EListLit (EBinOp "+" (ELit (LInt 240)) (EBinOp "/" (EVar "cp") (ELit (LInt 262144)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EBinOp "/" (EVar "cp") (ELit (LInt 4096))) (ELit (LInt 64)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EBinOp "/" (EVar "cp") (ELit (LInt 64))) (ELit (LInt 64)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EVar "cp") (ELit (LInt 64))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "escBytes" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "escBytes" ((PVar "bytes")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "b")) (EVar "byteEscapes")))) (EVar "bytes"))))
(DTypeSig false "byteEscapes" (TyApp (TyCon "Array") (TyCon "String")))
(DFunDef false "byteEscapes" () (EApp (EApp (EVar "arrayMakeWith") (ELit (LInt 256))) (ELam ((PVar "b")) (EBinOp "++" (ELit (LString "\\")) (EApp (EVar "hex2") (EVar "b"))))))
(DTypeSig false "hex2" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "hex2" ((PVar "b")) (EBinOp "++" (EApp (EVar "hexDigit") (EBinOp "/" (EVar "b") (ELit (LInt 16)))) (EApp (EVar "hexDigit") (EBinOp "%" (EVar "b") (ELit (LInt 16))))))
(DTypeSig false "hexDigit" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "hexDigit" ((PVar "d")) (EIf (EBinOp "<" (EVar "d") (ELit (LInt 10))) (EApp (EVar "intToString") (EVar "d")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 10))) (ELit (LString "A")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 11))) (ELit (LString "B")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 12))) (ELit (LString "C")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 13))) (ELit (LString "D")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 14))) (ELit (LString "E")) (EIf (EVar "otherwise") (ELit (LString "F")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig true "floatBitsHex" (TyFun (TyCon "Float") (TyCon "String")))
(DFunDef false "floatBitsHex" ((PVar "f")) (EBinOp "++" (ELit (LString "0x")) (EApp (EApp (EVar "bytesHexBE") (EApp (EVar "floatToBytes64") (EVar "f"))) (ELit (LInt 0)))))
(DTypeSig false "bytesHexBE" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "bytesHexBE" ((PVar "arr") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (ELit (LString "")) (EBinOp "++" (EApp (EVar "hex2") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EApp (EVar "bytesHexBE") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig false "cStringConstant" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "cStringConstant" ((PVar "text")) (EBlock (DoLet false false (PTuple PWild (PVar "ty") (PVar "constant")) (EApp (EVar "cStringParts") (EVar "text"))) (DoExpr (ETuple (EVar "ty") (EVar "constant")))))
(DTypeSig true "cStringParts" (TyFun (TyCon "String") (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))
(DFunDef false "cStringParts" ((PVar "text")) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "strBytes") (EVar "text"))) (DoLet false false (PVar "ty") (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EApp (EVar "lengthS") (EVar "bytes")) (ELit (LInt 1)))))) (ELit (LString " x i8]")))) (DoExpr (ETuple (EApp (EVar "lengthS") (EVar "bytes")) (EVar "ty") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "private unnamed_addr constant ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " c\""))) (EApp (EVar "$core.display") (EApp (EVar "escBytes") (EVar "bytes")))) (ELit (LString "\\00\"")))))))
(DTypeSig true "allConstWords" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "allConstWords" ((PList)) (EVar "True"))
(DFunDef false "allConstWords" ((PCons (PVar "w") (PVar "rest"))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "%"))) (EVar "w"))) (EApp (EVar "allConstWords") (EVar "rest"))))
(DTypeSig false "constWordInits" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "constWordInits" ((PList)) (ELit (LString "")))
(DFunDef false "constWordInits" ((PCons (PVar "w") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", i64 ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "constWordInits") (EVar "rest")))) (ELit (LString ""))))
(DTypeSig true "emitConstDataCell" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "emitConstDataCell" ((PVar "e")) (EApp (EApp (EVar "emitConstCell") (EVar "e")) (EVar "LN.GenDataCell")))
(DTypeSig true "emitConstCell" (TyFun (TyCon "Emit") (TyFun (TyCon "LN.GeneratedFamily") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "emitConstCell" ((PVar "e") (PVar "family") (PVar "headTag") (PVar "words")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "lengthS") (EVar "words"))) (DoLet false false (PVar "ty") (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (ELit (LString " x i64]")))) (DoLet false false (PVar "initBody") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " [i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "headTag")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "constWordInits") (EVar "words")))) (ELit (LString "]")))) (DoLet false false (PVar "key") (EApp (EApp (EVar "constCellKey") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "LN.familyTag") (EVar "family")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EVar "initBody"))) (ELit (LString ""))))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "e") "dictConstCache"))) (arm (PCon "Some" (PVar "gname")) () (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "gname"))) (ELit (LString " to i64)")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "gname") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "family")) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "gname")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "gname"))) (ELit (LString " = internal constant "))) (EApp (EVar "$core.display") (EVar "initBody"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "noteStaticCell") (EVar "e")) (EVar "gname")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "dictConstCache")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "gname")) (EUnOp "!" (EFieldAccess (EVar "e") "dictConstCache"))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "gname"))) (ELit (LString " to i64)"))))))))))
(DTypeSig true "constCellKey" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "constCellKey" ((PVar "e") (PVar "initBody")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "scopeWord") (EVar "e")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EVar "initBody"))) (ELit (LString ""))))
(DTypeSig true "noteStaticCell" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "noteStaticCell" ((PVar "e") (PVar "name") (PVar "words")) (EMatch (EFieldAccess (EVar "e") "staticCells") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "cells")) () (EApp (EApp (EVar "$setRef") (EVar "cells")) (EBinOp "::" (ETuple (EVar "name") (EVar "words")) (EUnOp "!" (EVar "cells")))))))
(DTypeSig true "emitCString" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "emitCString" ((PVar "e") (PVar "text")) (EBlock (DoLet false false (PVar "sym") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenCString")) (ELit (LString "")))) (DoLet false false (PTuple (PVar "ty") (PVar "constant")) (EApp (EVar "cStringConstant") (EVar "text"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "sym")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "sym")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "constant"))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (ELit (LString "@")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "sym"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "tagInt" false) (mem "boxFloat" false) (mem "u64CellTag" false) (mem "i64CellTag" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "symRef" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "emitGlobal" false) (mem "registerGlobal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapE" false) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "scopeWord" false) (mem "generatedName" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false) (mem "u64HalvesHex" false))))
(DTypeSig true "emitConstantVar" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitConstantVar" ((PVar "e") (PLit (LString "pi"))) (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (ELit (LString "3.141592653589793"))) (EVar "LTFloat")))
(DFunDef false "emitConstantVar" ((PVar "e") (PLit (LString "e"))) (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (ELit (LString "2.718281828459045"))) (EVar "LTFloat")))
(DFunDef false "emitConstantVar" (PWild (PLit (LString "intMaxBound"))) (ETuple (ELit (LString "9223372036854775807")) (EVar "LTInt")))
(DFunDef false "emitConstantVar" (PWild (PLit (LString "intMinBound"))) (ETuple (ELit (LString "-9223372036854775807")) (EVar "LTInt")))
(DFunDef false "emitConstantVar" (PWild (PLit (LString "charMinBound"))) (ETuple (ELit (LString "1")) (EVar "LTChar")))
(DFunDef false "emitConstantVar" (PWild (PLit (LString "charMaxBound"))) (ETuple (ELit (LString "2228223")) (EVar "LTChar")))
(DFunDef false "emitConstantVar" (PWild (PVar "name")) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "llvm: no constant ")) (EVar "name"))))
(DTypeSig true "emitLit" (TyFun (TyCon "Emit") (TyFun (TyCon "Lit") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitLit" ((PVar "e") (PCon "LInt" (PVar "n"))) (EBlock (DoLet false false (PVar "tagSafeMax") (ELit (LInt 2305843009213693951))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (EBinOp "-" (EUnOp "-" (EVar "tagSafeMax")) (ELit (LInt 1)))) (EBinOp "<=" (EVar "n") (EVar "tagSafeMax"))) (ETuple (EApp (EVar "intToString") (EBinOp "+" (EBinOp "*" (EVar "n") (ELit (LInt 2))) (ELit (LInt 1)))) (EVar "LTInt")) (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EApp (EVar "intToString") (EVar "n"))) (EVar "LTInt"))))))
(DFunDef false "emitLit" (PWild (PCon "LBool" (PVar "b"))) (ETuple (EIf (EVar "b") (ELit (LString "3")) (ELit (LString "1"))) (EVar "LTBool")))
(DFunDef false "emitLit" ((PVar "e") (PCon "LU64" (PVar "hi") (PVar "lo"))) (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "emitCell64Lit") (EVar "e")) (ELit (LString ".u64c"))) (EVar "u64CellTag")) (EVar "hi")) (EVar "lo")) (EVar "LTU64")))
(DFunDef false "emitLit" ((PVar "e") (PCon "LI64" (PVar "hi") (PVar "lo"))) (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "emitCell64Lit") (EVar "e")) (ELit (LString ".i64c"))) (EVar "i64CellTag")) (EVar "hi")) (EVar "lo")) (EVar "LTI64")))
(DFunDef false "emitLit" ((PVar "e") (PCon "LFloat" (PVar "f"))) (EBlock (DoLet false false (PVar "init") (EBinOp "++" (EBinOp "++" (ELit (LString "{ i64, double } { i64 2, double ")) (EApp (EVar "$core.display") (EApp (EVar "floatBitsHex") (EVar "f")))) (ELit (LString " }")))) (DoLet false false (PVar "key") (EApp (EApp (EVar "constCellKey") (EVar "e")) (EVar "init"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "e") "dictConstCache"))) (arm (PCon "Some" (PVar "gid")) () (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "gid"))) (ELit (LString " to i64)"))) (EVar "LTFloat"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "gid") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenFloat")) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "gid")) (ELit (LString "{ i64, double }")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "gid"))) (ELit (LString " = private unnamed_addr constant "))) (EApp (EVar "$core.display") (EVar "init"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "noteStaticCell") (EVar "e")) (EVar "gid")) (ELit (LInt 2)))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "dictConstCache")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "gid")) (EUnOp "!" (EFieldAccess (EVar "e") "dictConstCache"))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "gid"))) (ELit (LString " to i64)"))) (EVar "LTFloat")))))))))
(DFunDef false "emitLit" ((PVar "e") (PCon "LString" (PVar "s"))) (EBlock (DoLet false false (PVar "key") (EApp (EApp (EVar "constCellKey") (EVar "e")) (EVar "s"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "e") "strLitCache"))) (arm (PCon "Some" (PVar "cachedGid")) () (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "cachedGid"))) (ELit (LString " to i64)"))) (EVar "LTStr"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "strBytes") (EVar "s"))) (DoLet false false (PVar "n") (EApp (EVar "lengthS") (EVar "bytes"))) (DoLet false false (PVar "cpc") (EApp (EVar "arrayLength") (EApp (EVar "stringToChars") (EVar "s")))) (DoLet false false (PVar "gid") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenString")) (ELit (LString "")))) (DoLet false false (PVar "ty") (EBinOp "++" (EBinOp "++" (ELit (LString "{ i64, i64, i64, [")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (ELit (LString " x i8] }")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "gid")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "gid"))) (ELit (LString " = private unnamed_addr constant "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " { i64 1, i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "cpc")))) (ELit (LString ", ["))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (ELit (LString " x i8] c\""))) (EApp (EVar "$core.display") (EApp (EVar "escBytes") (EVar "bytes")))) (ELit (LString "\\00\" }"))))) (DoExpr (EApp (EApp (EApp (EVar "noteStaticCell") (EVar "e")) (EVar "gid")) (EBinOp "+" (ELit (LInt 3)) (EBinOp "/" (EBinOp "+" (EVar "n") (ELit (LInt 8))) (ELit (LInt 8)))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "strLitCache")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "gid")) (EUnOp "!" (EFieldAccess (EVar "e") "strLitCache"))))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "gid"))) (ELit (LString " to i64)"))) (EVar "LTStr")))))))))
(DFunDef false "emitLit" (PWild (PCon "LChar" (PVar "c"))) (EBlock (DoLet false false (PVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "c"))))) (DoExpr (ETuple (EApp (EVar "intToString") (EBinOp "+" (EBinOp "*" (EVar "cp") (ELit (LInt 2))) (ELit (LInt 1)))) (EVar "LTChar")))))
(DFunDef false "emitLit" (PWild (PCon "LUnit")) (ETuple (ELit (LString "1")) (EVar "LTUnit")))
(DFunDef false "emitLit" ((PVar "e") PWild) (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "non-Int/Float/Bool/String/Char/Unit literal"))))
(DTypeSig false "emitCell64Lit" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))))
(DFunDef false "emitCell64Lit" ((PVar "e") (PVar "prefix") (PVar "tag") (PVar "hi") (PVar "lo")) (EBlock (DoLet false false (PVar "family") (EIf (EBinOp "==" (EVar "prefix") (ELit (LString ".u64c"))) (EVar "LN.GenU64") (EVar "LN.GenI64"))) (DoLet false false (PVar "gid") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "family")) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "gid")) (ELit (LString "{ i64, i64 }")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "gid"))) (ELit (LString " = private unnamed_addr constant { i64, i64 } { i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "tag")))) (ELit (LString ", i64 u0x"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "u64HalvesHex") (EVar "hi")) (EVar "lo")))) (ELit (LString " }"))))) (DoExpr (EApp (EApp (EApp (EVar "noteStaticCell") (EVar "e")) (EVar "gid")) (ELit (LInt 2)))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "gid"))) (ELit (LString " to i64)"))))))
(DTypeSig true "strBytes" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "strBytes" ((PVar "s")) (EApp (EApp (EVar "strBytesGo") (EApp (EVar "stringToChars") (EVar "s"))) (ELit (LInt 0))))
(DTypeSig false "strBytesGo" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "strBytesGo" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EListLit) (EIf (EVar "otherwise") (EBinOp "++" (EApp (EVar "utf8Bytes") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EApp (EVar "strBytesGo") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "utf8Bytes" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "utf8Bytes" ((PVar "cp")) (EIf (EBinOp "<" (EVar "cp") (ELit (LInt 128))) (EListLit (EVar "cp")) (EIf (EBinOp "<" (EVar "cp") (ELit (LInt 2048))) (EListLit (EBinOp "+" (ELit (LInt 192)) (EBinOp "/" (EVar "cp") (ELit (LInt 64)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EVar "cp") (ELit (LInt 64))))) (EIf (EBinOp "<" (EVar "cp") (ELit (LInt 65536))) (EListLit (EBinOp "+" (ELit (LInt 224)) (EBinOp "/" (EVar "cp") (ELit (LInt 4096)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EBinOp "/" (EVar "cp") (ELit (LInt 64))) (ELit (LInt 64)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EVar "cp") (ELit (LInt 64))))) (EIf (EVar "otherwise") (EListLit (EBinOp "+" (ELit (LInt 240)) (EBinOp "/" (EVar "cp") (ELit (LInt 262144)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EBinOp "/" (EVar "cp") (ELit (LInt 4096))) (ELit (LInt 64)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EBinOp "/" (EVar "cp") (ELit (LInt 64))) (ELit (LInt 64)))) (EBinOp "+" (ELit (LInt 128)) (EBinOp "%" (EVar "cp") (ELit (LInt 64))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "escBytes" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "escBytes" ((PVar "bytes")) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "b")) (EVar "byteEscapes")))) (EVar "bytes"))))
(DTypeSig false "byteEscapes" (TyApp (TyCon "Array") (TyCon "String")))
(DFunDef false "byteEscapes" () (EApp (EApp (EVar "arrayMakeWith") (ELit (LInt 256))) (ELam ((PVar "b")) (EBinOp "++" (ELit (LString "\\")) (EApp (EVar "hex2") (EVar "b"))))))
(DTypeSig false "hex2" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "hex2" ((PVar "b")) (EBinOp "++" (EApp (EVar "hexDigit") (EBinOp "/" (EVar "b") (ELit (LInt 16)))) (EApp (EVar "hexDigit") (EBinOp "%" (EVar "b") (ELit (LInt 16))))))
(DTypeSig false "hexDigit" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "hexDigit" ((PVar "d")) (EIf (EBinOp "<" (EVar "d") (ELit (LInt 10))) (EApp (EVar "intToString") (EVar "d")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 10))) (ELit (LString "A")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 11))) (ELit (LString "B")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 12))) (ELit (LString "C")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 13))) (ELit (LString "D")) (EIf (EBinOp "==" (EVar "d") (ELit (LInt 14))) (ELit (LString "E")) (EIf (EVar "otherwise") (ELit (LString "F")) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig true "floatBitsHex" (TyFun (TyCon "Float") (TyCon "String")))
(DFunDef false "floatBitsHex" ((PVar "f")) (EBinOp "++" (ELit (LString "0x")) (EApp (EApp (EVar "bytesHexBE") (EApp (EVar "floatToBytes64") (EVar "f"))) (ELit (LInt 0)))))
(DTypeSig false "bytesHexBE" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "bytesHexBE" ((PVar "arr") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr"))) (ELit (LString "")) (EBinOp "++" (EApp (EVar "hex2") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EApp (EApp (EVar "bytesHexBE") (EVar "arr")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig false "cStringConstant" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "String"))))
(DFunDef false "cStringConstant" ((PVar "text")) (EBlock (DoLet false false (PTuple PWild (PVar "ty") (PVar "constant")) (EApp (EVar "cStringParts") (EVar "text"))) (DoExpr (ETuple (EVar "ty") (EVar "constant")))))
(DTypeSig true "cStringParts" (TyFun (TyCon "String") (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))
(DFunDef false "cStringParts" ((PVar "text")) (EBlock (DoLet false false (PVar "bytes") (EApp (EVar "strBytes") (EVar "text"))) (DoLet false false (PVar "ty") (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EApp (EVar "lengthS") (EVar "bytes")) (ELit (LInt 1)))))) (ELit (LString " x i8]")))) (DoExpr (ETuple (EApp (EVar "lengthS") (EVar "bytes")) (EVar "ty") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "private unnamed_addr constant ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " c\""))) (EApp (EVar "$core.display") (EApp (EVar "escBytes") (EVar "bytes")))) (ELit (LString "\\00\"")))))))
(DTypeSig true "allConstWords" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "allConstWords" ((PList)) (EVar "True"))
(DFunDef false "allConstWords" ((PCons (PVar "w") (PVar "rest"))) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "%"))) (EVar "w"))) (EApp (EVar "allConstWords") (EVar "rest"))))
(DTypeSig false "constWordInits" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "constWordInits" ((PList)) (ELit (LString "")))
(DFunDef false "constWordInits" ((PCons (PVar "w") (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString ", i64 ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "constWordInits") (EVar "rest")))) (ELit (LString ""))))
(DTypeSig true "emitConstDataCell" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "emitConstDataCell" ((PVar "e")) (EApp (EApp (EVar "emitConstCell") (EVar "e")) (EVar "LN.GenDataCell")))
(DTypeSig true "emitConstCell" (TyFun (TyCon "Emit") (TyFun (TyCon "LN.GeneratedFamily") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "emitConstCell" ((PVar "e") (PVar "family") (PVar "headTag") (PVar "words")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "lengthS") (EVar "words"))) (DoLet false false (PVar "ty") (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))) (ELit (LString " x i64]")))) (DoLet false false (PVar "initBody") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " [i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "headTag")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "constWordInits") (EVar "words")))) (ELit (LString "]")))) (DoLet false false (PVar "key") (EApp (EApp (EVar "constCellKey") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "LN.familyTag") (EVar "family")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EVar "initBody"))) (ELit (LString ""))))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "e") "dictConstCache"))) (arm (PCon "Some" (PVar "gname")) () (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "gname"))) (ELit (LString " to i64)")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "gname") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "family")) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "gname")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "gname"))) (ELit (LString " = internal constant "))) (EApp (EVar "$core.display") (EVar "initBody"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "noteStaticCell") (EVar "e")) (EVar "gname")) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "dictConstCache")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "gname")) (EUnOp "!" (EFieldAccess (EVar "e") "dictConstCache"))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "gname"))) (ELit (LString " to i64)"))))))))))
(DTypeSig true "constCellKey" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "constCellKey" ((PVar "e") (PVar "initBody")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "scopeWord") (EVar "e")))) (ELit (LString "|"))) (EApp (EVar "$core.display") (EVar "initBody"))) (ELit (LString ""))))
(DTypeSig true "noteStaticCell" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "noteStaticCell" ((PVar "e") (PVar "name") (PVar "words")) (EMatch (EFieldAccess (EVar "e") "staticCells") (arm (PCon "None") () (ELit LUnit)) (arm (PCon "Some" (PVar "cells")) () (EApp (EApp (EVar "$setRef") (EVar "cells")) (EBinOp "::" (ETuple (EVar "name") (EVar "words")) (EUnOp "!" (EVar "cells")))))))
(DTypeSig true "emitCString" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "emitCString" ((PVar "e") (PVar "text")) (EBlock (DoLet false false (PVar "sym") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenCString")) (ELit (LString "")))) (DoLet false false (PTuple (PVar "ty") (PVar "constant")) (EApp (EVar "cStringConstant") (EVar "text"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "sym")) (EVar "ty"))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "sym")))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "constant"))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (ELit (LString "@")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "sym"))))))
