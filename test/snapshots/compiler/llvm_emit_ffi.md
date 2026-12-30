# META
source_lines=419
stages=DESUGAR,MARK
# SOURCE
-- A call of a C function a program declared: marshalling each argument to its C
-- type and the result back.

import backend.llvm_emit_boxes.{
  untagInt, tagInt, boxFloat, boxU64, boxI64, unboxU64, unboxFloat
}
import backend.llvm_emit_calls.{rtLine, i64Ops}
import backend.llvm_emit_literals.{emitLit}
import backend.llvm_emit_state.{gapE, gapU, Emit}
import backend.llvm_emit_text.{
  freshLocal, freshReg, emit, registerL, moduleOrigin, emitLines
}
import backend.llvm_emit_types.{LTy(..)}
import backend.llvm_preamble.{declareLine, declareRuntime, ffiRuntimeDecls}
import backend.llvm_symbols.{
  CallConvention(..), LlvmParam(..), LlvmSymbol(..), Prototype(..),
  declareSymbol, prototypeText
}
import frontend.ast.{
  hostSymbol, Lit(..), isU64Head, isFixedIntHead, isI64Head, isBoxed64Head
}
import ir.extern_types.{ExternDeclFact}
import support.ordmap.{OrdMap, omInsert, omHasKey, omEmpty}

-- The FFI-ABI.md §1 heads, by NAME.  `Array` means `Array Int` and only that:
-- `tyHeadName` erases the element type, which is unambiguous here BECAUSE
-- `ffiCrossableTy` already rejected `Array` of anything else before this
-- signature could reach the emitter.
ffiCrossableHead : String -> Bool
ffiCrossableHead n =
  n == "Int"
    || n == "Float"
    || n == "Bool"
    || n == "Char"
    || n == "String"
    || n == "Unit"
    || n == "Array"
    || isFixedIntHead n

-- The parameter type of a head that crosses as a C type narrower than 64 bits:
-- `Bool` as C's `bool` (FFI-ABI.md §2.1a) and the tagged fixed-width integers as
-- their C twins (§2.1b).  The attribute is the extension C's ABI expects of a
-- caller.  A runtime extern never comes here: `ffiSigOf` answers only for a
-- `ForeignBinding`, and the runtime's own C returns a `Bool` as a full word.
ffiNarrowTy : String -> Option String
ffiNarrowTy "Bool" = Some "i8 zeroext"
ffiNarrowTy "U8" = Some "i8 zeroext"
ffiNarrowTy "U16" = Some "i16 zeroext"
ffiNarrowTy "U32" = Some "i32 zeroext"
ffiNarrowTy "I32" = Some "i32 signext"
ffiNarrowTy _ = None

-- The bare LLVM type of a narrow head.  A `Bool` is `i8`, not `i1`: an `i1`
-- result is the byte's low bit, which reads a C byte of 2 as false.
ffiNarrowBits : String -> String
ffiNarrowBits "Bool" = "i8"
ffiNarrowBits "U8" = "i8"
ffiNarrowBits "U16" = "i16"
ffiNarrowBits "U32" = "i32"
ffiNarrowBits "I32" = "i32"
ffiNarrowBits _ = "i64"

-- §2.1 `Int` and `Char` cross as plain `int64_t` (untagged); §2.2 `Float` crosses as an
-- unboxed `double`, never as the cell pointer; §2.3/§2.4 `String`/`Array Int`
-- cross as a `ptr`.  §2.6 `Unit` has no C type at all — see `ffiValueParams`.
ffiCParamTy : String -> String
ffiCParamTy "Float" = "double"
ffiCParamTy "String" = "ptr"
ffiCParamTy "Array" = "ptr"
ffiCParamTy t = optionOr "i64" (ffiNarrowTy t)

-- A narrow result carries no `zeroext` or `signext`: on a return the attribute
-- states that the callee extended the register, and AAPCS64 (Linux on AArch64)
-- leaves the bits above an 8- or 16-bit result unspecified.
ffiCRetTy : String -> String
ffiCRetTy "Unit" = "void"
ffiCRetTy "Float" = "double"
ffiCRetTy "String" = "ptr"
ffiCRetTy t = ffiNarrowBits t

-- §2.6: a `Unit` PARAMETER marshals to nothing — it does not appear in the C
-- call's argument list.  Dropped from the `declare` and the call site alike, by
-- this one function, so the two can never disagree about the C arity.
ffiValueParams : List String -> List String
ffiValueParams [] = []
ffiValueParams ("Unit" :: rest) = ffiValueParams rest
ffiValueParams (t :: rest) = t :: ffiValueParams rest

-- Prototype ownership includes unused declarations; expression bindings use only
-- the selected requirements. Two aliases share a declaration after ABI validation.
export
emitFfiDeclares : Emit -> Unit
emitFfiDeclares e = match e.nativePrototypes
  [] => ()
  rows =>
    registerL e (declareRuntime moduleOrigin ffiRuntimeDecls)
    emitLines e (map declareLine ffiRuntimeDecls)
    emitFfiDeclareSeen e omEmpty rows

emitFfiDeclareSeen : Emit -> OrdMap Unit -> List ExternDeclFact -> Unit
emitFfiDeclareSeen _ _ [] = ()
emitFfiDeclareSeen e seen (fact :: rest) =
  let sym = optionOr fact.declaredName (hostSymbol "c" fact.hostBindings)
  if omHasKey sym seen then
    emitFfiDeclareSeen e seen rest
  else
    match fact.callableShape
      Some shape =>
        let proto =
          FuncProto
            CCall
            (ffiCRetTy shape.resultHead)
            (map
              (t => LlvmParam (ffiCParamTy t) "")
              (ffiValueParams shape.parameterHeads))
            ""
        registerL e (declareSymbol (Foreign sym) proto !e.symOrigin)
        emit e ("declare " ++ prototypeText sym proto)
      None => panic ("internal error: missing-extern-abi: " ++ fact.symbol)
    emitFfiDeclareSeen e (omInsert sym () seen) rest

-- Medaka → C, per argument (FFI-ABI.md §2, outbound half).  Returns the
-- `(<ctype>, <operand>)` list for the call instruction, PLUS the §2.4 copy-back
-- worklist: one `(live Medaka array cell operand, outbound buffer pointer)` pair
-- per `Array` parameter, in argument order.  `outs` is the pairs of the arguments
-- before these.
--
-- The pairs are RETURNED rather than recomputed by a second pass, because
-- `ffiArrayIntOut` does not merely name the buffer — it EMITS the out-copy call
-- that creates it, so a parallel pass would emit a second copy per argument.
--
-- Each arm emits its own argument before it recurses: these helpers write
-- instructions as they run, so the order of the `let`s is the order of the setup.
export
ffiMarshalOut : Emit ->
  List (String, String) ->
  List String ->
  List String ->
  (List (String, String), List (String, String))
ffiMarshalOut _ _ [] _ = ([], [])
ffiMarshalOut _ _ _ [] = ([], [])
-- §2.6: marshals to nothing.  The argument EXPRESSION was already emitted (by
-- `emitArgs`, above) so its effects still happen; only the operand is dropped.
ffiMarshalOut e outs ("Unit" :: ts) (_ :: rest) = ffiMarshalOut e outs ts rest
-- §2.2: the C side receives the unboxed `double`, never the `{header, double}`
-- cell pointer — boxing is a backend-internal representation choice that must not
-- leak across an ABI whose other side has no concept of a Medaka heap cell.
ffiMarshalOut e outs ("Float" :: ts) (a :: rest) =
  let c = ("double", unboxFloat e a)
  let (cs, bufs) = ffiMarshalOut e outs ts rest
  (c :: cs, bufs)
ffiMarshalOut e outs ("String" :: ts) (a :: rest) =
  let c = ("ptr", ffiStrBytes e a)
  let (cs, bufs) = ffiMarshalOut e outs ts rest
  (c :: cs, bufs)
-- §2.4: the outbound copy, and the buffer it allocated joins the copy-back
-- worklist paired with the LIVE cell it was copied from.
ffiMarshalOut e outs ("Array" :: ts) (a :: rest) =
  let buf = ffiArrayIntOut e outs a
  let (cs, bufs) = ffiMarshalOut e ((a, buf) :: outs) ts rest
  (("ptr", buf) :: cs, (a, buf) :: bufs)
-- §2.1a, §2.1b: a `Bool` is 0 or 1 and a tagged fixed-width value is in its
-- type's range by construction, so narrowing the untagged word to the C type
-- loses nothing; `U64`/`I64` hand C the cell's payload.
ffiMarshalOut e outs (t :: ts) (a :: rest)
  | isSome (ffiNarrowTy t) =
    let n = freshReg e
    emit e "  \{n} = trunc i64 \{untagInt e a} to \{ffiNarrowBits t}"
    let c = (optionOr "i64" (ffiNarrowTy t), n)
    let (cs, bufs) = ffiMarshalOut e outs ts rest
    (c :: cs, bufs)
  | isBoxed64Head t =
    let c = ("i64", unboxU64 e a)
    let (cs, bufs) = ffiMarshalOut e outs ts rest
    (c :: cs, bufs)
-- §2.1: `Int`/`Char` are immediates — `ashr 1` to the plain C scalar.
ffiMarshalOut e outs (t :: ts) (a :: rest)
  | ffiCrossableHead t =
    let c = ("i64", untagInt e a)
    let (cs, bufs) = ffiMarshalOut e outs ts rest
    (c :: cs, bufs)
  | otherwise =
    gapU
      e
      "non-crossable parameter type '\{t}' reached the FFI lowering (compiler/FFI-ABI.md section 1)"
    ffiMarshalOut e outs ts rest

-- §2.3 Medaka → C: a BORROWED `const char*` into the String cell's own inline
-- payload — `{i64 tag, i64 byte_len, i64 cp_count, bytes…, '\0'}` (`mdk_str_lit`,
-- runtime/medaka_rt.c), so the bytes start at offset 24 and are NUL-terminated.
-- No copy, no allocation.  §2.5: valid for the duration of the call only, because
-- Boehm registers no root for a pointer the C side stashes past its own return.
ffiStrBytes : Emit -> String -> String
ffiStrBytes e v =
  let p = freshReg e
  emit e "  \{p} = inttoptr i64 \{v} to ptr"
  let q = freshReg e
  emit e "  \{q} = getelementptr i8, ptr \{p}, i64 24"
  q

-- §2.4 Medaka → C: a MANDATORY COPY, never the live cell.  The Medaka array cell
-- is `{i64 count, tagged elem…}` (`mdk_array_make`, runtime/medaka_rt.c) — its
-- elements are TAGGED words, so a raw `int64_t*` view of it would hand C every
-- value doubled-plus-one.  `mdk_ffi_array_int_out` allocates a flat untagged
-- buffer and copies.  The C side gets NO length channel here (§2.4 specifies a
-- flat `int64_t*`); a C function that needs the length takes it as its own
-- explicit `Int` parameter, author-written — see the report's Notes.
--
-- An array given twice crosses as one buffer: with a buffer each, the copy-back
-- of the second would write the old elements over what C wrote through the first.
-- `outs` is the array arguments before this one, with their buffers.
ffiArrayIntOut : Emit -> List (String, String) -> String -> String
ffiArrayIntOut e [] v =
  let p = freshReg e
  emit e (rtLine e p "ptr" "mdk_ffi_array_int_out" (i64Ops [v]))
  p
ffiArrayIntOut e outs v =
  let shared = fold (ffiSharedBuffer e v) "null" outs
  let p = freshReg e
  emit
    e
    (rtLine e p "ptr" "mdk_ffi_array_int_shared" [("i64", v), ("ptr", shared)])
  p

-- The buffer of the array argument [a] when it is the array [v], else [found].
ffiSharedBuffer : Emit -> String -> String -> (String, String) -> String
ffiSharedBuffer e v found (a, buf) =
  let same = freshReg e
  emit e "  \{same} = icmp eq i64 \{v}, \{a}"
  let p = freshReg e
  emit e "  \{p} = select i1 \{same}, ptr \{buf}, ptr \{found}"
  p

-- §2.4 C → Medaka, the COPY-BACK (#2164).  Emitted AFTER the call instruction,
-- once per `Array` parameter, in argument order.
--
-- Unconditional: a foreign signature does not say which arrays C writes, and copying
-- back one it left alone changes nothing.  Without it what C wrote stays in the
-- outbound buffer and the program sees its array unchanged.
export
ffiArrayCopyBack : Emit -> List (String, String) -> Unit
ffiArrayCopyBack _ [] = ()
ffiArrayCopyBack e ((a, buf) :: rest) =
  emit e (rtLine e "" "void" "mdk_ffi_array_int_in" [("i64", a), ("ptr", buf)])
  ffiArrayCopyBack e rest

-- C → Medaka (FFI-ABI.md §2, inbound half) + the call instruction itself.
export
ffiEmitCall : Emit -> String -> String -> List (String, String) -> (String, LTy)
-- §2.6: called for effect only; nothing is read from the C return register.
ffiEmitCall e fname "Unit" cargs =
  emit e (rtLine e "" "void" fname cargs)
  ("1", LTUnit)
-- §2.2: reboxed into a FRESH `{header, double}` cell on the Medaka side — C never
-- allocates, sees, or owns a Float cell.
ffiEmitCall e fname "Float" cargs =
  let d = freshReg e
  emit e (rtLine e d "double" fname cargs)
  (boxFloat e d, LTFloat)
-- §2.3: the copy is MANDATORY, not an optimisation to skip later — Medaka never
-- adopts a C-allocated buffer as a String cell.  `mdk_ffi_str_in` routes through
-- `mdk_str_lit`, the same alloc+memcpy every String-returning builtin uses, and
-- treats a NULL return as "".  Length comes from the NUL terminator, the only
-- channel a single C return value has.
ffiEmitCall e fname "String" cargs =
  let p = freshReg e
  emit e (rtLine e p "ptr" fname cargs)
  let r = freshReg e
  emit e (rtLine e r "i64" "mdk_ffi_str_in" [("ptr", p)])
  (r, LTStr)
-- §2.4 copies in a pointer plus a length, and a C return carries one value, so an
-- `Array Int` result cannot be copied: the call is refused.  The message points at
-- the out-parameter shape, which works because of the copy-back
-- (`ffiArrayCopyBack`).
ffiEmitCall e fname "Array" _ =
  gapE
    e
    "foreign call '\{fname}' returns 'Array Int', which has no length channel in a C return value (compiler/FFI-ABI.md section 2.4 specifies pointer PLUS length). Use an OUT-PARAMETER instead: declare the array as a parameter, allocate it on the Medaka side, and have the C side fill it in place — section 2.4 copies the buffer back into your array after the call returns"
-- §2.1 immediates, C → Medaka.  The returned C scalar is re-tagged
-- `(x << 1) | 1`, and the `LTy` follows the DECLARED head so `Bool`/`Char`
-- results print and branch as themselves.
--
-- The native reps of `Bool` and `Char` are subsets of the immediate space
-- (§8.1), and a foreign function is not bound to stay inside them, so neither is
-- merely tagged: `Bool` is normalised (`ffiNormalizeBool`) and `Char` is
-- validated (`ffiNormalizeChar`).  The predicates of `runtime/medaka_rt.c` are
-- tagged as they are, because that C is written to return exactly 0 or 1.
ffiEmitCall e fname "Bool" cargs =
  let r = freshReg e
  emit e (rtLine e r (ffiCRetTy "Bool") fname cargs)
  (ffiNormalizeBool e r, LTBool)
-- §2.1b: a narrow result is read at its C width and extended here, never by
-- trusting the register's upper bits, so it is in its type's range by
-- construction; a `U64` or `I64` result is boxed in its own cell.
ffiEmitCall e fname rty cargs
  | isSome (ffiNarrowTy rty) =
    let r = freshReg e
    emit e (rtLine e r (ffiCRetTy rty) fname cargs)
    let x = freshReg e
    let ext = if rty == "I32" then "sext" else "zext"
    emit e "  \{x} = \{ext} \{ffiNarrowBits rty} \{r} to i64"
    (tagInt e x, LTInt)
  | isU64Head rty =
    let r = freshReg e
    emit e (rtLine e r "i64" fname cargs)
    (boxU64 e r, LTU64)
  | isI64Head rty =
    let r = freshReg e
    emit e (rtLine e r "i64" fname cargs)
    (boxI64 e r, LTI64)
  | ffiCrossableHead rty =
    let r = freshReg e
    emit e (rtLine e r "i64" fname cargs)
    if rty == "Char" then
      (ffiNormalizeChar e fname r, LTChar)
    else
      (ffiCheckInt e fname r, LTInt)
  | otherwise =
    gapE
      e
      "non-crossable return type '\{rty}' reached the FFI lowering (compiler/FFI-ABI.md section 1)"

-- Inbound `Bool`: the byte C returned, onto the two words the rest of the
-- backend recognises: `1` for 0 and `3` for any other byte.  `if` tests the
-- untagged word for nonzero and `match` compares it with 3 and 1 exactly, so any
-- third word would make them disagree.
ffiNormalizeBool : Emit -> String -> String
ffiNormalizeBool e r =
  let b = freshReg e
  emit e "  \{b} = icmp ne i8 \{r}, 0"
  let z = freshReg e
  emit e "  \{z} = zext i1 \{b} to i64"
  tagInt e z

-- Inbound `Char`: TRAP on an out-of-range codepoint rather than tag it.
--
-- The decision (FFI-ABI.md §2.1, recorded there and not only here): a `Char` has
-- no C-side truthiness convention to normalise onto the way a `Bool` does, and
-- there is no defensible value to substitute — clamping to `charMaxBound` or
-- masking the low bits would invent a codepoint the C function never returned
-- and hand it on at exit 0, which is exactly the silent-wrongness this arm
-- exists to remove (AGENTS.md [W-QUIETER]: making a defect quieter is a severity
-- INCREASE).  FFI-ABI.md §4's "a foreign call cannot fail into Medaka" governs
-- the C function SIGNALLING failure through the effect system; it does not ask
-- the ABI to launder data C has already got wrong, and an abort is not a value
-- threaded back to a caller.
--
-- The predicate is VALIDITY, not merely bounds — the two are not the same set,
-- and reading `charMinBound`/`charMaxBound` as the whole story is what let a
-- surrogate through at exit 0 (review S0-1).  The ONE authority is the runtime's
-- own `mdk_char_from_code` (runtime/medaka_rt.c): valid iff
-- `n >= 0 && n <= 0x10FFFF && !(n >= 0xD800 && n <= 0xDFFF)` — i.e. a Unicode
-- SCALAR value, so the UTF-16 surrogate window 0xD800..0xDFFF (55296..57343) is
-- EXCLUDED even though it sits inside the bounds.  Every other `Char`-producing
-- path in the language agrees (the lexer rejects a surrogate literal;
-- `charFromCode 55296` is `None`), so accepting one here would have made the FFI
-- boundary the single door in the language through which an invalid `Char`
-- reaches `println` as malformed UTF-8, silently.
--
-- Lowered as three unsigned compares combined with `or`/`and` (this emitter is
-- phi-free by design): the low end needs no compare of its own because a
-- negative `long long` reads as a huge unsigned and fails `ult 1114112` the same
-- way an above-max value does.  The abort reuses @mdk_panic (already in the
-- preamble), so no new runtime entry point is needed; it prints
-- `runtime error [E-PANIC]: <msg>` and exits 1.
ffiNormalizeChar : Emit -> String -> String -> String
ffiNormalizeChar e fname r =
  let n = intToString (freshLocal e)
  let okL = "ffichar_ok" ++ n
  let badL = "ffichar_bad" ++ n
  let inRange = freshReg e
  let belowSurr = freshReg e
  let aboveSurr = freshReg e
  let notSurr = freshReg e
  let c = freshReg e
  emit e "  \{inRange} = icmp ult i64 \{r}, 1114112"
  emit e "  \{belowSurr} = icmp ult i64 \{r}, 55296"
  emit e "  \{aboveSurr} = icmp ugt i64 \{r}, 57343"
  emit e "  \{notSurr} = or i1 \{belowSurr}, \{aboveSurr}"
  emit e "  \{c} = and i1 \{inRange}, \{notSurr}"
  emit e "  br i1 \{c}, label %\{okL}, label %\{badL}"
  emit e (badL ++ ":")
  let (msg, _) =
    emitLit
      e
      (LString
        "foreign call '\{fname}' returned a value that is not a valid Char: a Char must be a Unicode scalar, i.e. in 0..1114111 excluding the UTF-16 surrogates 55296..57343 (compiler/FFI-ABI.md section 2.1); the C function must return a valid Unicode scalar for a 'Char' result")
  emit e (rtLine e "" "void" "mdk_panic" (i64Ops [msg]))
  emit e "  unreachable"
  emit e (okL ++ ":")
  tagInt e r

-- Inbound `Int`: an `int64_t` outside `Int`'s 63 bits would lose its top bit to
-- the tag, a different number at exit 0, so the boundary traps instead, as it
-- does for an invalid `Char`.  The value fits exactly when shifting it left one
-- bit and back reproduces it.  A C function that returns the full `int64_t`
-- range is declared `I64`.
ffiCheckInt : Emit -> String -> String -> String
ffiCheckInt e fname r =
  let n = intToString (freshLocal e)
  let okL = "ffiint_ok" ++ n
  let badL = "ffiint_bad" ++ n
  let t = freshReg e
  let back = freshReg e
  let fits = freshReg e
  emit e "  \{t} = shl i64 \{r}, 1"
  emit e "  \{back} = ashr i64 \{t}, 1"
  emit e "  \{fits} = icmp eq i64 \{back}, \{r}"
  emit e "  br i1 \{fits}, label %\{okL}, label %\{badL}"
  emit e (badL ++ ":")
  let (msg, _) =
    emitLit
      e
      (LString
        "foreign call '\{fname}' returned an int64_t outside Int's range -4611686018427387904..4611686018427387903 (compiler/FFI-ABI.md section 2.1a); declare the result I64 to receive the full int64_t range")
  emit e (rtLine e "" "void" "mdk_panic" (i64Ops [msg]))
  emit e "  unreachable"
  emit e (okL ++ ":")
  tagInt e r
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "untagInt" false) (mem "tagInt" false) (mem "boxFloat" false) (mem "boxU64" false) (mem "boxI64" false) (mem "unboxU64" false) (mem "unboxFloat" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "rtLine" false) (mem "i64Ops" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "emitLit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapE" false) (mem "gapU" false) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshLocal" false) (mem "freshReg" false) (mem "emit" false) (mem "registerL" false) (mem "moduleOrigin" false) (mem "emitLines" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseGroup ("backend" "llvm_preamble") ((mem "declareLine" false) (mem "declareRuntime" false) (mem "ffiRuntimeDecls" false))))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "LlvmSymbol" true) (mem "Prototype" true) (mem "declareSymbol" false) (mem "prototypeText" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "hostSymbol" false) (mem "Lit" true) (mem "isU64Head" false) (mem "isFixedIntHead" false) (mem "isI64Head" false) (mem "isBoxed64Head" false))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omEmpty" false))))
(DTypeSig false "ffiCrossableHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "ffiCrossableHead" ((PVar "n")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "n") (ELit (LString "Int"))) (EBinOp "==" (EVar "n") (ELit (LString "Float")))) (EBinOp "==" (EVar "n") (ELit (LString "Bool")))) (EBinOp "==" (EVar "n") (ELit (LString "Char")))) (EBinOp "==" (EVar "n") (ELit (LString "String")))) (EBinOp "==" (EVar "n") (ELit (LString "Unit")))) (EBinOp "==" (EVar "n") (ELit (LString "Array")))) (EApp (EVar "isFixedIntHead") (EVar "n"))))
(DTypeSig false "ffiNarrowTy" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "ffiNarrowTy" ((PLit (LString "Bool"))) (EApp (EVar "Some") (ELit (LString "i8 zeroext"))))
(DFunDef false "ffiNarrowTy" ((PLit (LString "U8"))) (EApp (EVar "Some") (ELit (LString "i8 zeroext"))))
(DFunDef false "ffiNarrowTy" ((PLit (LString "U16"))) (EApp (EVar "Some") (ELit (LString "i16 zeroext"))))
(DFunDef false "ffiNarrowTy" ((PLit (LString "U32"))) (EApp (EVar "Some") (ELit (LString "i32 zeroext"))))
(DFunDef false "ffiNarrowTy" ((PLit (LString "I32"))) (EApp (EVar "Some") (ELit (LString "i32 signext"))))
(DFunDef false "ffiNarrowTy" (PWild) (EVar "None"))
(DTypeSig false "ffiNarrowBits" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ffiNarrowBits" ((PLit (LString "Bool"))) (ELit (LString "i8")))
(DFunDef false "ffiNarrowBits" ((PLit (LString "U8"))) (ELit (LString "i8")))
(DFunDef false "ffiNarrowBits" ((PLit (LString "U16"))) (ELit (LString "i16")))
(DFunDef false "ffiNarrowBits" ((PLit (LString "U32"))) (ELit (LString "i32")))
(DFunDef false "ffiNarrowBits" ((PLit (LString "I32"))) (ELit (LString "i32")))
(DFunDef false "ffiNarrowBits" (PWild) (ELit (LString "i64")))
(DTypeSig false "ffiCParamTy" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ffiCParamTy" ((PLit (LString "Float"))) (ELit (LString "double")))
(DFunDef false "ffiCParamTy" ((PLit (LString "String"))) (ELit (LString "ptr")))
(DFunDef false "ffiCParamTy" ((PLit (LString "Array"))) (ELit (LString "ptr")))
(DFunDef false "ffiCParamTy" ((PVar "t")) (EApp (EApp (EVar "optionOr") (ELit (LString "i64"))) (EApp (EVar "ffiNarrowTy") (EVar "t"))))
(DTypeSig false "ffiCRetTy" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ffiCRetTy" ((PLit (LString "Unit"))) (ELit (LString "void")))
(DFunDef false "ffiCRetTy" ((PLit (LString "Float"))) (ELit (LString "double")))
(DFunDef false "ffiCRetTy" ((PLit (LString "String"))) (ELit (LString "ptr")))
(DFunDef false "ffiCRetTy" ((PVar "t")) (EApp (EVar "ffiNarrowBits") (EVar "t")))
(DTypeSig false "ffiValueParams" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ffiValueParams" ((PList)) (EListLit))
(DFunDef false "ffiValueParams" ((PCons (PLit (LString "Unit")) (PVar "rest"))) (EApp (EVar "ffiValueParams") (EVar "rest")))
(DFunDef false "ffiValueParams" ((PCons (PVar "t") (PVar "rest"))) (EBinOp "::" (EVar "t") (EApp (EVar "ffiValueParams") (EVar "rest"))))
(DTypeSig true "emitFfiDeclares" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "emitFfiDeclares" ((PVar "e")) (EMatch (EFieldAccess (EVar "e") "nativePrototypes") (arm (PList) () (ELit LUnit)) (arm (PVar "rows") () (EBlock (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EVar "declareRuntime") (EVar "moduleOrigin")) (EVar "ffiRuntimeDecls")))) (DoExpr (EApp (EApp (EVar "emitLines") (EVar "e")) (EApp (EApp (EVar "map") (EVar "declareLine")) (EVar "ffiRuntimeDecls")))) (DoExpr (EApp (EApp (EApp (EVar "emitFfiDeclareSeen") (EVar "e")) (EVar "omEmpty")) (EVar "rows")))))))
(DTypeSig false "emitFfiDeclareSeen" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "ExternDeclFact")) (TyCon "Unit")))))
(DFunDef false "emitFfiDeclareSeen" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "emitFfiDeclareSeen" ((PVar "e") (PVar "seen") (PCons (PVar "fact") (PVar "rest"))) (EBlock (DoLet false false (PVar "sym") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "fact") "declaredName")) (EApp (EApp (EVar "hostSymbol") (ELit (LString "c"))) (EFieldAccess (EVar "fact") "hostBindings")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "sym")) (EVar "seen")) (EApp (EApp (EApp (EVar "emitFfiDeclareSeen") (EVar "e")) (EVar "seen")) (EVar "rest")) (EBlock (DoExpr (EMatch (EFieldAccess (EVar "fact") "callableShape") (arm (PCon "Some" (PVar "shape")) () (EBlock (DoLet false false (PVar "proto") (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "CCall")) (EApp (EVar "ffiCRetTy") (EFieldAccess (EVar "shape") "resultHead"))) (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EApp (EApp (EVar "LlvmParam") (EApp (EVar "ffiCParamTy") (EVar "t"))) (ELit (LString ""))))) (EApp (EVar "ffiValueParams") (EFieldAccess (EVar "shape") "parameterHeads")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "Foreign") (EVar "sym"))) (EVar "proto")) (EUnOp "!" (EFieldAccess (EVar "e") "symOrigin"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "declare ")) (EApp (EApp (EVar "prototypeText") (EVar "sym")) (EVar "proto"))))))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "internal error: missing-extern-abi: ")) (EFieldAccess (EVar "fact") "symbol")))))) (DoExpr (EApp (EApp (EApp (EVar "emitFfiDeclareSeen") (EVar "e")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (ELit LUnit)) (EVar "seen"))) (EVar "rest"))))))))
(DTypeSig true "ffiMarshalOut" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "ffiMarshalOut" (PWild PWild (PList) PWild) (ETuple (EListLit) (EListLit)))
(DFunDef false "ffiMarshalOut" (PWild PWild PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "ffiMarshalOut" ((PVar "e") (PVar "outs") (PCons (PLit (LString "Unit")) (PVar "ts")) (PCons PWild (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "ffiMarshalOut") (EVar "e")) (EVar "outs")) (EVar "ts")) (EVar "rest")))
(DFunDef false "ffiMarshalOut" ((PVar "e") (PVar "outs") (PCons (PLit (LString "Float")) (PVar "ts")) (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PVar "c") (ETuple (ELit (LString "double")) (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "a")))) (DoLet false false (PTuple (PVar "cs") (PVar "bufs")) (EApp (EApp (EApp (EApp (EVar "ffiMarshalOut") (EVar "e")) (EVar "outs")) (EVar "ts")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "c") (EVar "cs")) (EVar "bufs")))))
(DFunDef false "ffiMarshalOut" ((PVar "e") (PVar "outs") (PCons (PLit (LString "String")) (PVar "ts")) (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PVar "c") (ETuple (ELit (LString "ptr")) (EApp (EApp (EVar "ffiStrBytes") (EVar "e")) (EVar "a")))) (DoLet false false (PTuple (PVar "cs") (PVar "bufs")) (EApp (EApp (EApp (EApp (EVar "ffiMarshalOut") (EVar "e")) (EVar "outs")) (EVar "ts")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "c") (EVar "cs")) (EVar "bufs")))))
(DFunDef false "ffiMarshalOut" ((PVar "e") (PVar "outs") (PCons (PLit (LString "Array")) (PVar "ts")) (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PVar "buf") (EApp (EApp (EApp (EVar "ffiArrayIntOut") (EVar "e")) (EVar "outs")) (EVar "a"))) (DoLet false false (PTuple (PVar "cs") (PVar "bufs")) (EApp (EApp (EApp (EApp (EVar "ffiMarshalOut") (EVar "e")) (EBinOp "::" (ETuple (EVar "a") (EVar "buf")) (EVar "outs"))) (EVar "ts")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (ETuple (ELit (LString "ptr")) (EVar "buf")) (EVar "cs")) (EBinOp "::" (ETuple (EVar "a") (EVar "buf")) (EVar "bufs"))))))
(DFunDef false "ffiMarshalOut" ((PVar "e") (PVar "outs") (PCons (PVar "t") (PVar "ts")) (PCons (PVar "a") (PVar "rest"))) (EIf (EApp (EVar "isSome") (EApp (EVar "ffiNarrowTy") (EVar "t"))) (EBlock (DoLet false false (PVar "n") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = trunc i64 "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "a")))) (ELit (LString " to "))) (EApp (EVar "$core.display") (EApp (EVar "ffiNarrowBits") (EVar "t")))) (ELit (LString ""))))) (DoLet false false (PVar "c") (ETuple (EApp (EApp (EVar "optionOr") (ELit (LString "i64"))) (EApp (EVar "ffiNarrowTy") (EVar "t"))) (EVar "n"))) (DoLet false false (PTuple (PVar "cs") (PVar "bufs")) (EApp (EApp (EApp (EApp (EVar "ffiMarshalOut") (EVar "e")) (EVar "outs")) (EVar "ts")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "c") (EVar "cs")) (EVar "bufs")))) (EIf (EApp (EVar "isBoxed64Head") (EVar "t")) (EBlock (DoLet false false (PVar "c") (ETuple (ELit (LString "i64")) (EApp (EApp (EVar "unboxU64") (EVar "e")) (EVar "a")))) (DoLet false false (PTuple (PVar "cs") (PVar "bufs")) (EApp (EApp (EApp (EApp (EVar "ffiMarshalOut") (EVar "e")) (EVar "outs")) (EVar "ts")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "c") (EVar "cs")) (EVar "bufs")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "ffiMarshalOut" ((PVar "e") (PVar "outs") (PCons (PVar "t") (PVar "ts")) (PCons (PVar "a") (PVar "rest"))) (EIf (EApp (EVar "ffiCrossableHead") (EVar "t")) (EBlock (DoLet false false (PVar "c") (ETuple (ELit (LString "i64")) (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "a")))) (DoLet false false (PTuple (PVar "cs") (PVar "bufs")) (EApp (EApp (EApp (EApp (EVar "ffiMarshalOut") (EVar "e")) (EVar "outs")) (EVar "ts")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "c") (EVar "cs")) (EVar "bufs")))) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "non-crossable parameter type '")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "' reached the FFI lowering (compiler/FFI-ABI.md section 1)"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "ffiMarshalOut") (EVar "e")) (EVar "outs")) (EVar "ts")) (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ffiStrBytes" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ffiStrBytes" ((PVar "e") (PVar "v")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "q") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 24"))))) (DoExpr (EVar "q"))))
(DTypeSig false "ffiArrayIntOut" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "ffiArrayIntOut" ((PVar "e") (PList) (PVar "v")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "p")) (ELit (LString "ptr"))) (ELit (LString "mdk_ffi_array_int_out"))) (EApp (EVar "i64Ops") (EListLit (EVar "v")))))) (DoExpr (EVar "p"))))
(DFunDef false "ffiArrayIntOut" ((PVar "e") (PVar "outs") (PVar "v")) (EBlock (DoLet false false (PVar "shared") (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "ffiSharedBuffer") (EVar "e")) (EVar "v"))) (ELit (LString "null"))) (EVar "outs"))) (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "p")) (ELit (LString "ptr"))) (ELit (LString "mdk_ffi_array_int_shared"))) (EListLit (ETuple (ELit (LString "i64")) (EVar "v")) (ETuple (ELit (LString "ptr")) (EVar "shared")))))) (DoExpr (EVar "p"))))
(DTypeSig false "ffiSharedBuffer" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "ffiSharedBuffer" ((PVar "e") (PVar "v") (PVar "found") (PTuple (PVar "a") (PVar "buf"))) (EBlock (DoLet false false (PVar "same") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "same"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ""))))) (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "same"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "buf"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString ""))))) (DoExpr (EVar "p"))))
(DTypeSig true "ffiArrayCopyBack" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit"))))
(DFunDef false "ffiArrayCopyBack" (PWild (PList)) (ELit LUnit))
(DFunDef false "ffiArrayCopyBack" ((PVar "e") (PCons (PTuple (PVar "a") (PVar "buf")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_ffi_array_int_in"))) (EListLit (ETuple (ELit (LString "i64")) (EVar "a")) (ETuple (ELit (LString "ptr")) (EVar "buf")))))) (DoExpr (EApp (EApp (EVar "ffiArrayCopyBack") (EVar "e")) (EVar "rest")))))
(DTypeSig true "ffiEmitCall" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "ffiEmitCall" ((PVar "e") (PVar "fname") (PLit (LString "Unit")) (PVar "cargs")) (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (EVar "fname")) (EVar "cargs")))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit")))))
(DFunDef false "ffiEmitCall" ((PVar "e") (PVar "fname") (PLit (LString "Float")) (PVar "cargs")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "d")) (ELit (LString "double"))) (EVar "fname")) (EVar "cargs")))) (DoExpr (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "d")) (EVar "LTFloat")))))
(DFunDef false "ffiEmitCall" ((PVar "e") (PVar "fname") (PLit (LString "String")) (PVar "cargs")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "p")) (ELit (LString "ptr"))) (EVar "fname")) (EVar "cargs")))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_ffi_str_in"))) (EListLit (ETuple (ELit (LString "ptr")) (EVar "p")))))) (DoExpr (ETuple (EVar "r") (EVar "LTStr")))))
(DFunDef false "ffiEmitCall" ((PVar "e") (PVar "fname") (PLit (LString "Array")) PWild) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "foreign call '")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "' returns 'Array Int', which has no length channel in a C return value (compiler/FFI-ABI.md section 2.4 specifies pointer PLUS length). Use an OUT-PARAMETER instead: declare the array as a parameter, allocate it on the Medaka side, and have the C side fill it in place — section 2.4 copies the buffer back into your array after the call returns")))))
(DFunDef false "ffiEmitCall" ((PVar "e") (PVar "fname") (PLit (LString "Bool")) (PVar "cargs")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (EApp (EVar "ffiCRetTy") (ELit (LString "Bool")))) (EVar "fname")) (EVar "cargs")))) (DoExpr (ETuple (EApp (EApp (EVar "ffiNormalizeBool") (EVar "e")) (EVar "r")) (EVar "LTBool")))))
(DFunDef false "ffiEmitCall" ((PVar "e") (PVar "fname") (PVar "rty") (PVar "cargs")) (EIf (EApp (EVar "isSome") (EApp (EVar "ffiNarrowTy") (EVar "rty"))) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (EApp (EVar "ffiCRetTy") (EVar "rty"))) (EVar "fname")) (EVar "cargs")))) (DoLet false false (PVar "x") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "ext") (EIf (EBinOp "==" (EVar "rty") (ELit (LString "I32"))) (ELit (LString "sext")) (ELit (LString "zext")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "ext"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ffiNarrowBits") (EVar "rty")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " to i64"))))) (DoExpr (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "x")) (EVar "LTInt")))) (EIf (EApp (EVar "isU64Head") (EVar "rty")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (EVar "fname")) (EVar "cargs")))) (DoExpr (ETuple (EApp (EApp (EVar "boxU64") (EVar "e")) (EVar "r")) (EVar "LTU64")))) (EIf (EApp (EVar "isI64Head") (EVar "rty")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (EVar "fname")) (EVar "cargs")))) (DoExpr (ETuple (EApp (EApp (EVar "boxI64") (EVar "e")) (EVar "r")) (EVar "LTI64")))) (EIf (EApp (EVar "ffiCrossableHead") (EVar "rty")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (EVar "fname")) (EVar "cargs")))) (DoExpr (EIf (EBinOp "==" (EVar "rty") (ELit (LString "Char"))) (ETuple (EApp (EApp (EApp (EVar "ffiNormalizeChar") (EVar "e")) (EVar "fname")) (EVar "r")) (EVar "LTChar")) (ETuple (EApp (EApp (EApp (EVar "ffiCheckInt") (EVar "e")) (EVar "fname")) (EVar "r")) (EVar "LTInt"))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "non-crossable return type '")) (EApp (EVar "$core.display") (EVar "rty"))) (ELit (LString "' reached the FFI lowering (compiler/FFI-ABI.md section 1)")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "ffiNormalizeBool" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ffiNormalizeBool" ((PVar "e") (PVar "r")) (EBlock (DoLet false false (PVar "b") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " = icmp ne i8 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "z") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "z"))) (ELit (LString " = zext i1 "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " to i64"))))) (DoExpr (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "z")))))
(DTypeSig false "ffiNormalizeChar" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "ffiNormalizeChar" ((PVar "e") (PVar "fname") (PVar "r")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "okL") (EBinOp "++" (ELit (LString "ffichar_ok")) (EVar "n"))) (DoLet false false (PVar "badL") (EBinOp "++" (ELit (LString "ffichar_bad")) (EVar "n"))) (DoLet false false (PVar "inRange") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "belowSurr") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "aboveSurr") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "notSurr") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "inRange"))) (ELit (LString " = icmp ult i64 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 1114112"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "belowSurr"))) (ELit (LString " = icmp ult i64 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 55296"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "aboveSurr"))) (ELit (LString " = icmp ugt i64 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 57343"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "notSurr"))) (ELit (LString " = or i1 "))) (EApp (EVar "$core.display") (EVar "belowSurr"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "aboveSurr"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = and i1 "))) (EApp (EVar "$core.display") (EVar "inRange"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "notSurr"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "okL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "badL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "badL") (ELit (LString ":"))))) (DoLet false false (PTuple (PVar "msg") PWild) (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LString") (EBinOp "++" (EBinOp "++" (ELit (LString "foreign call '")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "' returned a value that is not a valid Char: a Char must be a Unicode scalar, i.e. in 0..1114111 excluding the UTF-16 surrogates 55296..57343 (compiler/FFI-ABI.md section 2.1); the C function must return a valid Unicode scalar for a 'Char' result")))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_panic"))) (EApp (EVar "i64Ops") (EListLit (EVar "msg")))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "okL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "r")))))
(DTypeSig false "ffiCheckInt" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "ffiCheckInt" ((PVar "e") (PVar "fname") (PVar "r")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "okL") (EBinOp "++" (ELit (LString "ffiint_ok")) (EVar "n"))) (DoLet false false (PVar "badL") (EBinOp "++" (ELit (LString "ffiint_bad")) (EVar "n"))) (DoLet false false (PVar "t") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "back") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "fits") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString " = shl i64 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 1"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "back"))) (ELit (LString " = ashr i64 "))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ", 1"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "fits"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "back"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "fits"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "okL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "badL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "badL") (ELit (LString ":"))))) (DoLet false false (PTuple (PVar "msg") PWild) (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LString") (EBinOp "++" (EBinOp "++" (ELit (LString "foreign call '")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "' returned an int64_t outside Int's range -4611686018427387904..4611686018427387903 (compiler/FFI-ABI.md section 2.1a); declare the result I64 to receive the full int64_t range")))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_panic"))) (EApp (EVar "i64Ops") (EListLit (EVar "msg")))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "okL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "r")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "untagInt" false) (mem "tagInt" false) (mem "boxFloat" false) (mem "boxU64" false) (mem "boxI64" false) (mem "unboxU64" false) (mem "unboxFloat" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "rtLine" false) (mem "i64Ops" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "emitLit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapE" false) (mem "gapU" false) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshLocal" false) (mem "freshReg" false) (mem "emit" false) (mem "registerL" false) (mem "moduleOrigin" false) (mem "emitLines" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseGroup ("backend" "llvm_preamble") ((mem "declareLine" false) (mem "declareRuntime" false) (mem "ffiRuntimeDecls" false))))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "LlvmSymbol" true) (mem "Prototype" true) (mem "declareSymbol" false) (mem "prototypeText" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "hostSymbol" false) (mem "Lit" true) (mem "isU64Head" false) (mem "isFixedIntHead" false) (mem "isI64Head" false) (mem "isBoxed64Head" false))))
(DUse false (UseGroup ("ir" "extern_types") ((mem "ExternDeclFact" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omHasKey" false) (mem "omEmpty" false))))
(DTypeSig false "ffiCrossableHead" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "ffiCrossableHead" ((PVar "n")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "n") (ELit (LString "Int"))) (EBinOp "==" (EVar "n") (ELit (LString "Float")))) (EBinOp "==" (EVar "n") (ELit (LString "Bool")))) (EBinOp "==" (EVar "n") (ELit (LString "Char")))) (EBinOp "==" (EVar "n") (ELit (LString "String")))) (EBinOp "==" (EVar "n") (ELit (LString "Unit")))) (EBinOp "==" (EVar "n") (ELit (LString "Array")))) (EApp (EVar "isFixedIntHead") (EVar "n"))))
(DTypeSig false "ffiNarrowTy" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "ffiNarrowTy" ((PLit (LString "Bool"))) (EApp (EVar "Some") (ELit (LString "i8 zeroext"))))
(DFunDef false "ffiNarrowTy" ((PLit (LString "U8"))) (EApp (EVar "Some") (ELit (LString "i8 zeroext"))))
(DFunDef false "ffiNarrowTy" ((PLit (LString "U16"))) (EApp (EVar "Some") (ELit (LString "i16 zeroext"))))
(DFunDef false "ffiNarrowTy" ((PLit (LString "U32"))) (EApp (EVar "Some") (ELit (LString "i32 zeroext"))))
(DFunDef false "ffiNarrowTy" ((PLit (LString "I32"))) (EApp (EVar "Some") (ELit (LString "i32 signext"))))
(DFunDef false "ffiNarrowTy" (PWild) (EVar "None"))
(DTypeSig false "ffiNarrowBits" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ffiNarrowBits" ((PLit (LString "Bool"))) (ELit (LString "i8")))
(DFunDef false "ffiNarrowBits" ((PLit (LString "U8"))) (ELit (LString "i8")))
(DFunDef false "ffiNarrowBits" ((PLit (LString "U16"))) (ELit (LString "i16")))
(DFunDef false "ffiNarrowBits" ((PLit (LString "U32"))) (ELit (LString "i32")))
(DFunDef false "ffiNarrowBits" ((PLit (LString "I32"))) (ELit (LString "i32")))
(DFunDef false "ffiNarrowBits" (PWild) (ELit (LString "i64")))
(DTypeSig false "ffiCParamTy" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ffiCParamTy" ((PLit (LString "Float"))) (ELit (LString "double")))
(DFunDef false "ffiCParamTy" ((PLit (LString "String"))) (ELit (LString "ptr")))
(DFunDef false "ffiCParamTy" ((PLit (LString "Array"))) (ELit (LString "ptr")))
(DFunDef false "ffiCParamTy" ((PVar "t")) (EApp (EApp (EVar "optionOr") (ELit (LString "i64"))) (EApp (EVar "ffiNarrowTy") (EVar "t"))))
(DTypeSig false "ffiCRetTy" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "ffiCRetTy" ((PLit (LString "Unit"))) (ELit (LString "void")))
(DFunDef false "ffiCRetTy" ((PLit (LString "Float"))) (ELit (LString "double")))
(DFunDef false "ffiCRetTy" ((PLit (LString "String"))) (ELit (LString "ptr")))
(DFunDef false "ffiCRetTy" ((PVar "t")) (EApp (EVar "ffiNarrowBits") (EVar "t")))
(DTypeSig false "ffiValueParams" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "ffiValueParams" ((PList)) (EListLit))
(DFunDef false "ffiValueParams" ((PCons (PLit (LString "Unit")) (PVar "rest"))) (EApp (EVar "ffiValueParams") (EVar "rest")))
(DFunDef false "ffiValueParams" ((PCons (PVar "t") (PVar "rest"))) (EBinOp "::" (EVar "t") (EApp (EVar "ffiValueParams") (EVar "rest"))))
(DTypeSig true "emitFfiDeclares" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "emitFfiDeclares" ((PVar "e")) (EMatch (EFieldAccess (EVar "e") "nativePrototypes") (arm (PList) () (ELit LUnit)) (arm (PVar "rows") () (EBlock (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EVar "declareRuntime") (EVar "moduleOrigin")) (EVar "ffiRuntimeDecls")))) (DoExpr (EApp (EApp (EVar "emitLines") (EVar "e")) (EApp (EApp (EMethodRef "map") (EVar "declareLine")) (EVar "ffiRuntimeDecls")))) (DoExpr (EApp (EApp (EApp (EVar "emitFfiDeclareSeen") (EVar "e")) (EVar "omEmpty")) (EVar "rows")))))))
(DTypeSig false "emitFfiDeclareSeen" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyApp (TyCon "List") (TyCon "ExternDeclFact")) (TyCon "Unit")))))
(DFunDef false "emitFfiDeclareSeen" (PWild PWild (PList)) (ELit LUnit))
(DFunDef false "emitFfiDeclareSeen" ((PVar "e") (PVar "seen") (PCons (PVar "fact") (PVar "rest"))) (EBlock (DoLet false false (PVar "sym") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "fact") "declaredName")) (EApp (EApp (EVar "hostSymbol") (ELit (LString "c"))) (EFieldAccess (EVar "fact") "hostBindings")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "sym")) (EVar "seen")) (EApp (EApp (EApp (EVar "emitFfiDeclareSeen") (EVar "e")) (EVar "seen")) (EVar "rest")) (EBlock (DoExpr (EMatch (EFieldAccess (EVar "fact") "callableShape") (arm (PCon "Some" (PVar "shape")) () (EBlock (DoLet false false (PVar "proto") (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "CCall")) (EApp (EVar "ffiCRetTy") (EFieldAccess (EVar "shape") "resultHead"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EApp (EApp (EVar "LlvmParam") (EApp (EVar "ffiCParamTy") (EVar "t"))) (ELit (LString ""))))) (EApp (EVar "ffiValueParams") (EFieldAccess (EVar "shape") "parameterHeads")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "Foreign") (EVar "sym"))) (EVar "proto")) (EUnOp "!" (EFieldAccess (EVar "e") "symOrigin"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "declare ")) (EApp (EApp (EVar "prototypeText") (EVar "sym")) (EVar "proto"))))))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "internal error: missing-extern-abi: ")) (EFieldAccess (EVar "fact") "symbol")))))) (DoExpr (EApp (EApp (EApp (EVar "emitFfiDeclareSeen") (EVar "e")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (ELit LUnit)) (EVar "seen"))) (EVar "rest"))))))))
(DTypeSig true "ffiMarshalOut" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "ffiMarshalOut" (PWild PWild (PList) PWild) (ETuple (EListLit) (EListLit)))
(DFunDef false "ffiMarshalOut" (PWild PWild PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "ffiMarshalOut" ((PVar "e") (PVar "outs") (PCons (PLit (LString "Unit")) (PVar "ts")) (PCons PWild (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "ffiMarshalOut") (EVar "e")) (EVar "outs")) (EVar "ts")) (EVar "rest")))
(DFunDef false "ffiMarshalOut" ((PVar "e") (PVar "outs") (PCons (PLit (LString "Float")) (PVar "ts")) (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PVar "c") (ETuple (ELit (LString "double")) (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "a")))) (DoLet false false (PTuple (PVar "cs") (PVar "bufs")) (EApp (EApp (EApp (EApp (EVar "ffiMarshalOut") (EVar "e")) (EVar "outs")) (EVar "ts")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "c") (EVar "cs")) (EVar "bufs")))))
(DFunDef false "ffiMarshalOut" ((PVar "e") (PVar "outs") (PCons (PLit (LString "String")) (PVar "ts")) (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PVar "c") (ETuple (ELit (LString "ptr")) (EApp (EApp (EVar "ffiStrBytes") (EVar "e")) (EVar "a")))) (DoLet false false (PTuple (PVar "cs") (PVar "bufs")) (EApp (EApp (EApp (EApp (EVar "ffiMarshalOut") (EVar "e")) (EVar "outs")) (EVar "ts")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "c") (EVar "cs")) (EVar "bufs")))))
(DFunDef false "ffiMarshalOut" ((PVar "e") (PVar "outs") (PCons (PLit (LString "Array")) (PVar "ts")) (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PVar "buf") (EApp (EApp (EApp (EVar "ffiArrayIntOut") (EVar "e")) (EVar "outs")) (EVar "a"))) (DoLet false false (PTuple (PVar "cs") (PVar "bufs")) (EApp (EApp (EApp (EApp (EVar "ffiMarshalOut") (EVar "e")) (EBinOp "::" (ETuple (EVar "a") (EVar "buf")) (EVar "outs"))) (EVar "ts")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (ETuple (ELit (LString "ptr")) (EVar "buf")) (EVar "cs")) (EBinOp "::" (ETuple (EVar "a") (EVar "buf")) (EVar "bufs"))))))
(DFunDef false "ffiMarshalOut" ((PVar "e") (PVar "outs") (PCons (PVar "t") (PVar "ts")) (PCons (PVar "a") (PVar "rest"))) (EIf (EApp (EVar "isSome") (EApp (EVar "ffiNarrowTy") (EVar "t"))) (EBlock (DoLet false false (PVar "n") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = trunc i64 "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "a")))) (ELit (LString " to "))) (EApp (EVar "$core.display") (EApp (EVar "ffiNarrowBits") (EVar "t")))) (ELit (LString ""))))) (DoLet false false (PVar "c") (ETuple (EApp (EApp (EVar "optionOr") (ELit (LString "i64"))) (EApp (EVar "ffiNarrowTy") (EVar "t"))) (EVar "n"))) (DoLet false false (PTuple (PVar "cs") (PVar "bufs")) (EApp (EApp (EApp (EApp (EVar "ffiMarshalOut") (EVar "e")) (EVar "outs")) (EVar "ts")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "c") (EVar "cs")) (EVar "bufs")))) (EIf (EApp (EVar "isBoxed64Head") (EVar "t")) (EBlock (DoLet false false (PVar "c") (ETuple (ELit (LString "i64")) (EApp (EApp (EVar "unboxU64") (EVar "e")) (EVar "a")))) (DoLet false false (PTuple (PVar "cs") (PVar "bufs")) (EApp (EApp (EApp (EApp (EVar "ffiMarshalOut") (EVar "e")) (EVar "outs")) (EVar "ts")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "c") (EVar "cs")) (EVar "bufs")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "ffiMarshalOut" ((PVar "e") (PVar "outs") (PCons (PVar "t") (PVar "ts")) (PCons (PVar "a") (PVar "rest"))) (EIf (EApp (EVar "ffiCrossableHead") (EVar "t")) (EBlock (DoLet false false (PVar "c") (ETuple (ELit (LString "i64")) (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "a")))) (DoLet false false (PTuple (PVar "cs") (PVar "bufs")) (EApp (EApp (EApp (EApp (EVar "ffiMarshalOut") (EVar "e")) (EVar "outs")) (EVar "ts")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EVar "c") (EVar "cs")) (EVar "bufs")))) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "non-crossable parameter type '")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "' reached the FFI lowering (compiler/FFI-ABI.md section 1)"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "ffiMarshalOut") (EVar "e")) (EVar "outs")) (EVar "ts")) (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ffiStrBytes" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ffiStrBytes" ((PVar "e") (PVar "v")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "q") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 24"))))) (DoExpr (EVar "q"))))
(DTypeSig false "ffiArrayIntOut" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "ffiArrayIntOut" ((PVar "e") (PList) (PVar "v")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "p")) (ELit (LString "ptr"))) (ELit (LString "mdk_ffi_array_int_out"))) (EApp (EVar "i64Ops") (EListLit (EVar "v")))))) (DoExpr (EVar "p"))))
(DFunDef false "ffiArrayIntOut" ((PVar "e") (PVar "outs") (PVar "v")) (EBlock (DoLet false false (PVar "shared") (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "ffiSharedBuffer") (EVar "e")) (EVar "v"))) (ELit (LString "null"))) (EVar "outs"))) (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "p")) (ELit (LString "ptr"))) (ELit (LString "mdk_ffi_array_int_shared"))) (EListLit (ETuple (ELit (LString "i64")) (EVar "v")) (ETuple (ELit (LString "ptr")) (EVar "shared")))))) (DoExpr (EVar "p"))))
(DTypeSig false "ffiSharedBuffer" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "ffiSharedBuffer" ((PVar "e") (PVar "v") (PVar "found") (PTuple (PVar "a") (PVar "buf"))) (EBlock (DoLet false false (PVar "same") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "same"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ""))))) (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "same"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "buf"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString ""))))) (DoExpr (EVar "p"))))
(DTypeSig true "ffiArrayCopyBack" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit"))))
(DFunDef false "ffiArrayCopyBack" (PWild (PList)) (ELit LUnit))
(DFunDef false "ffiArrayCopyBack" ((PVar "e") (PCons (PTuple (PVar "a") (PVar "buf")) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_ffi_array_int_in"))) (EListLit (ETuple (ELit (LString "i64")) (EVar "a")) (ETuple (ELit (LString "ptr")) (EVar "buf")))))) (DoExpr (EApp (EApp (EVar "ffiArrayCopyBack") (EVar "e")) (EVar "rest")))))
(DTypeSig true "ffiEmitCall" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "ffiEmitCall" ((PVar "e") (PVar "fname") (PLit (LString "Unit")) (PVar "cargs")) (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (EVar "fname")) (EVar "cargs")))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit")))))
(DFunDef false "ffiEmitCall" ((PVar "e") (PVar "fname") (PLit (LString "Float")) (PVar "cargs")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "d")) (ELit (LString "double"))) (EVar "fname")) (EVar "cargs")))) (DoExpr (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "d")) (EVar "LTFloat")))))
(DFunDef false "ffiEmitCall" ((PVar "e") (PVar "fname") (PLit (LString "String")) (PVar "cargs")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "p")) (ELit (LString "ptr"))) (EVar "fname")) (EVar "cargs")))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_ffi_str_in"))) (EListLit (ETuple (ELit (LString "ptr")) (EVar "p")))))) (DoExpr (ETuple (EVar "r") (EVar "LTStr")))))
(DFunDef false "ffiEmitCall" ((PVar "e") (PVar "fname") (PLit (LString "Array")) PWild) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "foreign call '")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "' returns 'Array Int', which has no length channel in a C return value (compiler/FFI-ABI.md section 2.4 specifies pointer PLUS length). Use an OUT-PARAMETER instead: declare the array as a parameter, allocate it on the Medaka side, and have the C side fill it in place — section 2.4 copies the buffer back into your array after the call returns")))))
(DFunDef false "ffiEmitCall" ((PVar "e") (PVar "fname") (PLit (LString "Bool")) (PVar "cargs")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (EApp (EVar "ffiCRetTy") (ELit (LString "Bool")))) (EVar "fname")) (EVar "cargs")))) (DoExpr (ETuple (EApp (EApp (EVar "ffiNormalizeBool") (EVar "e")) (EVar "r")) (EVar "LTBool")))))
(DFunDef false "ffiEmitCall" ((PVar "e") (PVar "fname") (PVar "rty") (PVar "cargs")) (EIf (EApp (EVar "isSome") (EApp (EVar "ffiNarrowTy") (EVar "rty"))) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (EApp (EVar "ffiCRetTy") (EVar "rty"))) (EVar "fname")) (EVar "cargs")))) (DoLet false false (PVar "x") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "ext") (EIf (EBinOp "==" (EVar "rty") (ELit (LString "I32"))) (ELit (LString "sext")) (ELit (LString "zext")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "ext"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "ffiNarrowBits") (EVar "rty")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " to i64"))))) (DoExpr (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "x")) (EVar "LTInt")))) (EIf (EApp (EVar "isU64Head") (EVar "rty")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (EVar "fname")) (EVar "cargs")))) (DoExpr (ETuple (EApp (EApp (EVar "boxU64") (EVar "e")) (EVar "r")) (EVar "LTU64")))) (EIf (EApp (EVar "isI64Head") (EVar "rty")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (EVar "fname")) (EVar "cargs")))) (DoExpr (ETuple (EApp (EApp (EVar "boxI64") (EVar "e")) (EVar "r")) (EVar "LTI64")))) (EIf (EApp (EVar "ffiCrossableHead") (EVar "rty")) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (EVar "fname")) (EVar "cargs")))) (DoExpr (EIf (EBinOp "==" (EVar "rty") (ELit (LString "Char"))) (ETuple (EApp (EApp (EApp (EVar "ffiNormalizeChar") (EVar "e")) (EVar "fname")) (EVar "r")) (EVar "LTChar")) (ETuple (EApp (EApp (EApp (EVar "ffiCheckInt") (EVar "e")) (EVar "fname")) (EVar "r")) (EVar "LTInt"))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "non-crossable return type '")) (EApp (EVar "$core.display") (EVar "rty"))) (ELit (LString "' reached the FFI lowering (compiler/FFI-ABI.md section 1)")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "ffiNormalizeBool" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "ffiNormalizeBool" ((PVar "e") (PVar "r")) (EBlock (DoLet false false (PVar "b") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " = icmp ne i8 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "z") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "z"))) (ELit (LString " = zext i1 "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " to i64"))))) (DoExpr (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "z")))))
(DTypeSig false "ffiNormalizeChar" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "ffiNormalizeChar" ((PVar "e") (PVar "fname") (PVar "r")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "okL") (EBinOp "++" (ELit (LString "ffichar_ok")) (EVar "n"))) (DoLet false false (PVar "badL") (EBinOp "++" (ELit (LString "ffichar_bad")) (EVar "n"))) (DoLet false false (PVar "inRange") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "belowSurr") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "aboveSurr") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "notSurr") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "inRange"))) (ELit (LString " = icmp ult i64 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 1114112"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "belowSurr"))) (ELit (LString " = icmp ult i64 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 55296"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "aboveSurr"))) (ELit (LString " = icmp ugt i64 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 57343"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "notSurr"))) (ELit (LString " = or i1 "))) (EApp (EVar "$core.display") (EVar "belowSurr"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "aboveSurr"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = and i1 "))) (EApp (EVar "$core.display") (EVar "inRange"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "notSurr"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "okL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "badL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "badL") (ELit (LString ":"))))) (DoLet false false (PTuple (PVar "msg") PWild) (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LString") (EBinOp "++" (EBinOp "++" (ELit (LString "foreign call '")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "' returned a value that is not a valid Char: a Char must be a Unicode scalar, i.e. in 0..1114111 excluding the UTF-16 surrogates 55296..57343 (compiler/FFI-ABI.md section 2.1); the C function must return a valid Unicode scalar for a 'Char' result")))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_panic"))) (EApp (EVar "i64Ops") (EListLit (EVar "msg")))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "okL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "r")))))
(DTypeSig false "ffiCheckInt" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "ffiCheckInt" ((PVar "e") (PVar "fname") (PVar "r")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "okL") (EBinOp "++" (ELit (LString "ffiint_ok")) (EVar "n"))) (DoLet false false (PVar "badL") (EBinOp "++" (ELit (LString "ffiint_bad")) (EVar "n"))) (DoLet false false (PVar "t") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "back") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "fits") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString " = shl i64 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 1"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "back"))) (ELit (LString " = ashr i64 "))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ", 1"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "fits"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "back"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "fits"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "okL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "badL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "badL") (ELit (LString ":"))))) (DoLet false false (PTuple (PVar "msg") PWild) (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LString") (EBinOp "++" (EBinOp "++" (ELit (LString "foreign call '")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "' returned an int64_t outside Int's range -4611686018427387904..4611686018427387903 (compiler/FFI-ABI.md section 2.1a); declare the result I64 to receive the full int64_t range")))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_panic"))) (EApp (EVar "i64Ops") (EListLit (EVar "msg")))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "okL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "r")))))
