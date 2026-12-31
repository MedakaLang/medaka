# META
source_lines=210
stages=DESUGAR,MARK
# SOURCE
-- The `Char` and `String` externs.

import eval.abort.{runtimePanic}
import eval.marshal.{
  unString, unChar, orderingToValue, optionToValue, charToVChar, unInt
}
import eval.value.{Value(..)}
import support.diag_codes.{DiagCode(..)}
import support.util.{mapOption}

export
pDebugStringLit : Value e -> <e> Value e
pDebugStringLit (VString s) = VString (debugStringLit s)
pDebugStringLit _ = panic "debugStringLit: not a String"

export
pDebugCharLit : Value e -> <e> Value e
pDebugCharLit (VChar s) = VString (debugCharLit (unChar (VChar s)))
pDebugCharLit _ = panic "debugCharLit: not a Char"

export
pStringToFloat : Value e -> <e> Value e
pStringToFloat (VString s) = optionToValue (mapOption VFloat (stringToFloat s))
pStringToFloat _ = panic "stringToFloat: not a String"

export
charPred : (Char -> Bool) -> Value e -> <e> Value e
charPred f (VChar s) = VBool (f (unChar (VChar s)))
charPred _ _ = panic "char predicate: not a Char"

export
pCharToStr : Value e -> <e> Value e
pCharToStr (VChar s) = VString s
pCharToStr _ = panic "charToStr: not a Char"

export
pCharCode : Value e -> <e> Value e
pCharCode (VChar s) = VInt (charCode (arrayGetUnsafe 0 (stringToChars s)))
pCharCode _ = panic "charCode: not a Char"

export
pCharFromCode : Value e -> <e> Value e
pCharFromCode (VInt n) = optionToValue (mapOption charToVChar (charFromCode n))
pCharFromCode _ = panic "charFromCode: not an Int"

export
pCharToUpper : Value e -> <e> Value e
pCharToUpper (VChar s) = VChar (charToStr (charToUpper (unChar (VChar s))))
pCharToUpper _ = panic "charToUpper: not a Char"

export
pCharToLower : Value e -> <e> Value e
pCharToLower (VChar s) = VChar (charToStr (charToLower (unChar (VChar s))))
pCharToLower _ = panic "charToLower: not a Char"

export
pStringLength : Value e -> <e> Value e
pStringLength (VString s) = VInt (stringLength s)
pStringLength _ = panic "stringLength: not a String"

export
pStringByteLength : Value e -> <e> Value e
pStringByteLength (VString s) = VInt (arrayLength (stringToUtf8Bytes s))
pStringByteLength _ = panic "stringByteLength: not a String"

export
pStringConcat : Value e -> <e> Value e
pStringConcat (VList vs) = VString (stringConcat (map unString vs))
pStringConcat _ = panic "stringConcat: not a List"

export
pStringToChars : Value e -> <e> Value e
pStringToChars (VString s) =
  VArray (arrayFromList (map charToVChar (toList (stringToChars s))))
pStringToChars _ = panic "stringToChars: not a String"

export
pStringFromChars : Value e -> <e> Value e
pStringFromChars (VArray vs) =
  VString (stringFromChars (arrayFromList (map unChar (toList vs))))
pStringFromChars _ = panic "stringFromChars: not an Array"

export
pStringToUtf8Bytes : Value e -> <e> Value e
pStringToUtf8Bytes (VString s) =
  VArray (arrayFromList (map VInt (toList (stringToUtf8Bytes s))))
pStringToUtf8Bytes _ = panic "stringToUtf8Bytes: not a String"

export
pStringFromUtf8Bytes : Value e -> <e> Value e
pStringFromUtf8Bytes (VArray vs) =
  VString (stringFromUtf8Bytes (arrayFromList (map unInt (toList vs))))
pStringFromUtf8Bytes _ = panic "stringFromUtf8Bytes: not an Array"

export
pStringToUpper : Value e -> <e> Value e
pStringToUpper (VString s) = VString (stringToUpper s)
pStringToUpper _ = panic "stringToUpper: not a String"

export
pStringToLower : Value e -> <e> Value e
pStringToLower (VString s) = VString (stringToLower s)
pStringToLower _ = panic "stringToLower: not a String"

export
pStringCompare : Value e -> Value e -> <e> Value e
pStringCompare (VString a) (VString b) = orderingToValue (stringCompare a b)
pStringCompare _ _ = panic "stringCompare: not Strings"

export
pStringIndexOf : Value e -> Value e -> <e> Value e
pStringIndexOf (VString needle) (VString hay) =
  optionToValue (mapOption VInt (stringIndexOf needle hay))
pStringIndexOf _ _ = panic "stringIndexOf: not Strings"

export
pStringStartsWith : Value e -> Value e -> <e> Value e
pStringStartsWith (VString p) (VString s) =
  VBool (stringSlice 0 (stringLength p) s == p)
pStringStartsWith _ _ = panic "stringStartsWith: not Strings"

export
pStringEndsWith : Value e -> Value e -> <e> Value e
pStringEndsWith (VString p) (VString s) =
  VBool (stringSlice (stringLength s - stringLength p) (stringLength s) s == p)
pStringEndsWith _ _ = panic "stringEndsWith: not Strings"

-- Host-level mirrors of the byte-level externs, in codepoint terms.
export
pStringCountOccurrences : Value e -> Value e -> <e> Value e
pStringCountOccurrences (VString n) (VString h) = VInt (evalCountOcc n h)
pStringCountOccurrences _ _ = panic "stringCountOccurrences: not Strings"

evalCountOcc : String -> String -> Int
evalCountOcc n h = if n == "" then 0 else evalCountOccGo n h 0

evalCountOccGo : String -> String -> Int -> Int
evalCountOccGo n h acc = match stringIndexOf n h
  None => acc
  Some i =>
    evalCountOccGo
      n
      (stringSlice (i + stringLength n) (stringLength h) h)
      (acc + 1)

export
pStringLastIndexOf : Value e -> Value e -> <e> Value e
pStringLastIndexOf (VString n) (VString h) =
  optionToValue (mapOption VInt (evalLastIndexOf n h))
pStringLastIndexOf _ _ = panic "stringLastIndexOf: not Strings"

export
pStringToInt : Value e -> <e> Value e
pStringToInt (VString s) = optionToValue (mapOption VInt (stringToInt s))
pStringToInt _ = panic "stringToInt: not a String"

export
pStringReverse : Value e -> <e> Value e
pStringReverse (VString s) = VString (stringReverse s)
pStringReverse _ = panic "stringReverse: not a String"

export
pStringJoin : Value e -> Value e -> <e> Value e
pStringJoin (VString sep) (VList vs) =
  VString (stringJoin sep (map unString vs))
pStringJoin _ _ = panic "stringJoin: bad operands"

evalLastIndexOf : String -> String -> Option Int
-- The offset of the last hit.  An empty needle matches at the end of the haystack.
-- lint-disable-next-line rule-stdlib-reimpl
evalLastIndexOf n h =
  if n == "" then Some (stringLength h) else stringLastIndexOf n h

export
pStringSlice : Value e -> Value e -> Value e -> <e> Value e
pStringSlice (VInt lo) (VInt hi) (VString s) = VString (stringSlice lo hi s)
pStringSlice _ _ _ = panic "stringSlice: bad operands"

export
pStringCodepointAtByte : Value e -> Value e -> <e> Value e
pStringCodepointAtByte (VString s) (VInt b) = VInt (stringCodepointAtByte s b)
pStringCodepointAtByte _ _ = panic "stringCodepointAtByte: bad operands"

export
pStringFindBytesFrom : Value e -> Value e -> Value e -> <e> Value e
pStringFindBytesFrom (VString n) (VString h) (VInt from) =
  VInt (stringFindBytesFrom n h from)
pStringFindBytesFrom _ _ _ = panic "stringFindBytesFrom: bad operands"

-- Whether byte offset [at] of [s] is its end or the start of a character.  The
-- decoder reads a byte inside one as the start of some longer character, so
-- what it read must also be what is written there.
isBoundary : String -> Int -> Bool
isBoundary s at
  | at < 0 || at > stringByteLength s = False
  | at == stringByteLength s = True
  | otherwise = match charFromCode (stringCodepointAtByte s at / 8)
    Some c => stringFindBytesFrom (charToStr c) s at == at
    None => False

export
pStringSliceBytes : Value e -> Value e -> Value e -> <e> Value e
pStringSliceBytes (VInt lo) (VInt hi) (VString s) =
  if lo <= hi && isBoundary s lo && isBoundary s hi then
    VString (stringSliceBytes lo hi s)
  else
    runtimePanic
      EPanic
      "stdlib/string.mdk sliceBetween: the cursors do not bound a slice of one string (offset out of range, reversed, or inside a character)"
pStringSliceBytes _ _ _ = panic "stringSliceBytes: bad operands"
# DESUGAR
(DUse false (UseGroup ("eval" "abort") ((mem "runtimePanic" false))))
(DUse false (UseGroup ("eval" "marshal") ((mem "unString" false) (mem "unChar" false) (mem "orderingToValue" false) (mem "optionToValue" false) (mem "charToVChar" false) (mem "unInt" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "mapOption" false))))
(DTypeSig true "pDebugStringLit" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pDebugStringLit" ((PCon "VString" (PVar "s"))) (EApp (EVar "VString") (EApp (EVar "debugStringLit") (EVar "s"))))
(DFunDef false "pDebugStringLit" (PWild) (EApp (EVar "panic") (ELit (LString "debugStringLit: not a String"))))
(DTypeSig true "pDebugCharLit" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pDebugCharLit" ((PCon "VChar" (PVar "s"))) (EApp (EVar "VString") (EApp (EVar "debugCharLit") (EApp (EVar "unChar") (EApp (EVar "VChar") (EVar "s"))))))
(DFunDef false "pDebugCharLit" (PWild) (EApp (EVar "panic") (ELit (LString "debugCharLit: not a Char"))))
(DTypeSig true "pStringToFloat" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringToFloat" ((PCon "VString" (PVar "s"))) (EApp (EVar "optionToValue") (EApp (EApp (EVar "mapOption") (EVar "VFloat")) (EApp (EVar "stringToFloat") (EVar "s")))))
(DFunDef false "pStringToFloat" (PWild) (EApp (EVar "panic") (ELit (LString "stringToFloat: not a String"))))
(DTypeSig true "charPred" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "charPred" ((PVar "f") (PCon "VChar" (PVar "s"))) (EApp (EVar "VBool") (EApp (EVar "f") (EApp (EVar "unChar") (EApp (EVar "VChar") (EVar "s"))))))
(DFunDef false "charPred" (PWild PWild) (EApp (EVar "panic") (ELit (LString "char predicate: not a Char"))))
(DTypeSig true "pCharToStr" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pCharToStr" ((PCon "VChar" (PVar "s"))) (EApp (EVar "VString") (EVar "s")))
(DFunDef false "pCharToStr" (PWild) (EApp (EVar "panic") (ELit (LString "charToStr: not a Char"))))
(DTypeSig true "pCharCode" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pCharCode" ((PCon "VChar" (PVar "s"))) (EApp (EVar "VInt") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "s"))))))
(DFunDef false "pCharCode" (PWild) (EApp (EVar "panic") (ELit (LString "charCode: not a Char"))))
(DTypeSig true "pCharFromCode" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pCharFromCode" ((PCon "VInt" (PVar "n"))) (EApp (EVar "optionToValue") (EApp (EApp (EVar "mapOption") (EVar "charToVChar")) (EApp (EVar "charFromCode") (EVar "n")))))
(DFunDef false "pCharFromCode" (PWild) (EApp (EVar "panic") (ELit (LString "charFromCode: not an Int"))))
(DTypeSig true "pCharToUpper" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pCharToUpper" ((PCon "VChar" (PVar "s"))) (EApp (EVar "VChar") (EApp (EVar "charToStr") (EApp (EVar "charToUpper") (EApp (EVar "unChar") (EApp (EVar "VChar") (EVar "s")))))))
(DFunDef false "pCharToUpper" (PWild) (EApp (EVar "panic") (ELit (LString "charToUpper: not a Char"))))
(DTypeSig true "pCharToLower" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pCharToLower" ((PCon "VChar" (PVar "s"))) (EApp (EVar "VChar") (EApp (EVar "charToStr") (EApp (EVar "charToLower") (EApp (EVar "unChar") (EApp (EVar "VChar") (EVar "s")))))))
(DFunDef false "pCharToLower" (PWild) (EApp (EVar "panic") (ELit (LString "charToLower: not a Char"))))
(DTypeSig true "pStringLength" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringLength" ((PCon "VString" (PVar "s"))) (EApp (EVar "VInt") (EApp (EVar "stringLength") (EVar "s"))))
(DFunDef false "pStringLength" (PWild) (EApp (EVar "panic") (ELit (LString "stringLength: not a String"))))
(DTypeSig true "pStringByteLength" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringByteLength" ((PCon "VString" (PVar "s"))) (EApp (EVar "VInt") (EApp (EVar "arrayLength") (EApp (EVar "stringToUtf8Bytes") (EVar "s")))))
(DFunDef false "pStringByteLength" (PWild) (EApp (EVar "panic") (ELit (LString "stringByteLength: not a String"))))
(DTypeSig true "pStringConcat" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringConcat" ((PCon "VList" (PVar "vs"))) (EApp (EVar "VString") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EVar "unString")) (EVar "vs")))))
(DFunDef false "pStringConcat" (PWild) (EApp (EVar "panic") (ELit (LString "stringConcat: not a List"))))
(DTypeSig true "pStringToChars" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringToChars" ((PCon "VString" (PVar "s"))) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "charToVChar")) (EApp (EVar "toList") (EApp (EVar "stringToChars") (EVar "s")))))))
(DFunDef false "pStringToChars" (PWild) (EApp (EVar "panic") (ELit (LString "stringToChars: not a String"))))
(DTypeSig true "pStringFromChars" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringFromChars" ((PCon "VArray" (PVar "vs"))) (EApp (EVar "VString") (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "unChar")) (EApp (EVar "toList") (EVar "vs")))))))
(DFunDef false "pStringFromChars" (PWild) (EApp (EVar "panic") (ELit (LString "stringFromChars: not an Array"))))
(DTypeSig true "pStringToUtf8Bytes" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringToUtf8Bytes" ((PCon "VString" (PVar "s"))) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "VInt")) (EApp (EVar "toList") (EApp (EVar "stringToUtf8Bytes") (EVar "s")))))))
(DFunDef false "pStringToUtf8Bytes" (PWild) (EApp (EVar "panic") (ELit (LString "stringToUtf8Bytes: not a String"))))
(DTypeSig true "pStringFromUtf8Bytes" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringFromUtf8Bytes" ((PCon "VArray" (PVar "vs"))) (EApp (EVar "VString") (EApp (EVar "stringFromUtf8Bytes") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "unInt")) (EApp (EVar "toList") (EVar "vs")))))))
(DFunDef false "pStringFromUtf8Bytes" (PWild) (EApp (EVar "panic") (ELit (LString "stringFromUtf8Bytes: not an Array"))))
(DTypeSig true "pStringToUpper" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringToUpper" ((PCon "VString" (PVar "s"))) (EApp (EVar "VString") (EApp (EVar "stringToUpper") (EVar "s"))))
(DFunDef false "pStringToUpper" (PWild) (EApp (EVar "panic") (ELit (LString "stringToUpper: not a String"))))
(DTypeSig true "pStringToLower" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringToLower" ((PCon "VString" (PVar "s"))) (EApp (EVar "VString") (EApp (EVar "stringToLower") (EVar "s"))))
(DFunDef false "pStringToLower" (PWild) (EApp (EVar "panic") (ELit (LString "stringToLower: not a String"))))
(DTypeSig true "pStringCompare" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pStringCompare" ((PCon "VString" (PVar "a")) (PCon "VString" (PVar "b"))) (EApp (EVar "orderingToValue") (EApp (EApp (EVar "stringCompare") (EVar "a")) (EVar "b"))))
(DFunDef false "pStringCompare" (PWild PWild) (EApp (EVar "panic") (ELit (LString "stringCompare: not Strings"))))
(DTypeSig true "pStringIndexOf" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pStringIndexOf" ((PCon "VString" (PVar "needle")) (PCon "VString" (PVar "hay"))) (EApp (EVar "optionToValue") (EApp (EApp (EVar "mapOption") (EVar "VInt")) (EApp (EApp (EVar "stringIndexOf") (EVar "needle")) (EVar "hay")))))
(DFunDef false "pStringIndexOf" (PWild PWild) (EApp (EVar "panic") (ELit (LString "stringIndexOf: not Strings"))))
(DTypeSig true "pStringStartsWith" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pStringStartsWith" ((PCon "VString" (PVar "p")) (PCon "VString" (PVar "s"))) (EApp (EVar "VBool") (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EApp (EVar "stringLength") (EVar "p"))) (EVar "s")) (EVar "p"))))
(DFunDef false "pStringStartsWith" (PWild PWild) (EApp (EVar "panic") (ELit (LString "stringStartsWith: not Strings"))))
(DTypeSig true "pStringEndsWith" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pStringEndsWith" ((PCon "VString" (PVar "p")) (PCon "VString" (PVar "s"))) (EApp (EVar "VBool") (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (EApp (EVar "stringLength") (EVar "p")))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")) (EVar "p"))))
(DFunDef false "pStringEndsWith" (PWild PWild) (EApp (EVar "panic") (ELit (LString "stringEndsWith: not Strings"))))
(DTypeSig true "pStringCountOccurrences" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pStringCountOccurrences" ((PCon "VString" (PVar "n")) (PCon "VString" (PVar "h"))) (EApp (EVar "VInt") (EApp (EApp (EVar "evalCountOcc") (EVar "n")) (EVar "h"))))
(DFunDef false "pStringCountOccurrences" (PWild PWild) (EApp (EVar "panic") (ELit (LString "stringCountOccurrences: not Strings"))))
(DTypeSig false "evalCountOcc" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "evalCountOcc" ((PVar "n") (PVar "h")) (EIf (EBinOp "==" (EVar "n") (ELit (LString ""))) (ELit (LInt 0)) (EApp (EApp (EApp (EVar "evalCountOccGo") (EVar "n")) (EVar "h")) (ELit (LInt 0)))))
(DTypeSig false "evalCountOccGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "evalCountOccGo" ((PVar "n") (PVar "h") (PVar "acc")) (EMatch (EApp (EApp (EVar "stringIndexOf") (EVar "n")) (EVar "h")) (arm (PCon "None") () (EVar "acc")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "evalCountOccGo") (EVar "n")) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "n")))) (EApp (EVar "stringLength") (EVar "h"))) (EVar "h"))) (EBinOp "+" (EVar "acc") (ELit (LInt 1)))))))
(DTypeSig true "pStringLastIndexOf" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pStringLastIndexOf" ((PCon "VString" (PVar "n")) (PCon "VString" (PVar "h"))) (EApp (EVar "optionToValue") (EApp (EApp (EVar "mapOption") (EVar "VInt")) (EApp (EApp (EVar "evalLastIndexOf") (EVar "n")) (EVar "h")))))
(DFunDef false "pStringLastIndexOf" (PWild PWild) (EApp (EVar "panic") (ELit (LString "stringLastIndexOf: not Strings"))))
(DTypeSig true "pStringToInt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringToInt" ((PCon "VString" (PVar "s"))) (EApp (EVar "optionToValue") (EApp (EApp (EVar "mapOption") (EVar "VInt")) (EApp (EVar "stringToInt") (EVar "s")))))
(DFunDef false "pStringToInt" (PWild) (EApp (EVar "panic") (ELit (LString "stringToInt: not a String"))))
(DTypeSig true "pStringReverse" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringReverse" ((PCon "VString" (PVar "s"))) (EApp (EVar "VString") (EApp (EVar "stringReverse") (EVar "s"))))
(DFunDef false "pStringReverse" (PWild) (EApp (EVar "panic") (ELit (LString "stringReverse: not a String"))))
(DTypeSig true "pStringJoin" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pStringJoin" ((PCon "VString" (PVar "sep")) (PCon "VList" (PVar "vs"))) (EApp (EVar "VString") (EApp (EApp (EVar "stringJoin") (EVar "sep")) (EApp (EApp (EVar "map") (EVar "unString")) (EVar "vs")))))
(DFunDef false "pStringJoin" (PWild PWild) (EApp (EVar "panic") (ELit (LString "stringJoin: bad operands"))))
(DTypeSig false "evalLastIndexOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "evalLastIndexOf" ((PVar "n") (PVar "h")) (EIf (EBinOp "==" (EVar "n") (ELit (LString ""))) (EApp (EVar "Some") (EApp (EVar "stringLength") (EVar "h"))) (EApp (EApp (EVar "stringLastIndexOf") (EVar "n")) (EVar "h"))))
(DTypeSig true "pStringSlice" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pStringSlice" ((PCon "VInt" (PVar "lo")) (PCon "VInt" (PVar "hi")) (PCon "VString" (PVar "s"))) (EApp (EVar "VString") (EApp (EApp (EApp (EVar "stringSlice") (EVar "lo")) (EVar "hi")) (EVar "s"))))
(DFunDef false "pStringSlice" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "stringSlice: bad operands"))))
(DTypeSig true "pStringCodepointAtByte" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pStringCodepointAtByte" ((PCon "VString" (PVar "s")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VInt") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "b"))))
(DFunDef false "pStringCodepointAtByte" (PWild PWild) (EApp (EVar "panic") (ELit (LString "stringCodepointAtByte: bad operands"))))
(DTypeSig true "pStringFindBytesFrom" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pStringFindBytesFrom" ((PCon "VString" (PVar "n")) (PCon "VString" (PVar "h")) (PCon "VInt" (PVar "from"))) (EApp (EVar "VInt") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (EVar "n")) (EVar "h")) (EVar "from"))))
(DFunDef false "pStringFindBytesFrom" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "stringFindBytesFrom: bad operands"))))
(DTypeSig false "isBoundary" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isBoundary" ((PVar "s") (PVar "at")) (EIf (EBinOp "||" (EBinOp "<" (EVar "at") (ELit (LInt 0))) (EBinOp ">" (EVar "at") (EApp (EVar "stringByteLength") (EVar "s")))) (EVar "False") (EIf (EBinOp "==" (EVar "at") (EApp (EVar "stringByteLength") (EVar "s"))) (EVar "True") (EIf (EVar "otherwise") (EMatch (EApp (EVar "charFromCode") (EBinOp "/" (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "at")) (ELit (LInt 8)))) (arm (PCon "Some" (PVar "c")) () (EBinOp "==" (EApp (EApp (EApp (EVar "stringFindBytesFrom") (EApp (EVar "charToStr") (EVar "c"))) (EVar "s")) (EVar "at")) (EVar "at"))) (arm (PCon "None") () (EVar "False"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "pStringSliceBytes" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pStringSliceBytes" ((PCon "VInt" (PVar "lo")) (PCon "VInt" (PVar "hi")) (PCon "VString" (PVar "s"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<=" (EVar "lo") (EVar "hi")) (EApp (EApp (EVar "isBoundary") (EVar "s")) (EVar "lo"))) (EApp (EApp (EVar "isBoundary") (EVar "s")) (EVar "hi"))) (EApp (EVar "VString") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "lo")) (EVar "hi")) (EVar "s"))) (EApp (EApp (EVar "runtimePanic") (EVar "EPanic")) (ELit (LString "stdlib/string.mdk sliceBetween: the cursors do not bound a slice of one string (offset out of range, reversed, or inside a character)")))))
(DFunDef false "pStringSliceBytes" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "stringSliceBytes: bad operands"))))
# MARK
(DUse false (UseGroup ("eval" "abort") ((mem "runtimePanic" false))))
(DUse false (UseGroup ("eval" "marshal") ((mem "unString" false) (mem "unChar" false) (mem "orderingToValue" false) (mem "optionToValue" false) (mem "charToVChar" false) (mem "unInt" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("support" "util") ((mem "mapOption" false))))
(DTypeSig true "pDebugStringLit" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pDebugStringLit" ((PCon "VString" (PVar "s"))) (EApp (EVar "VString") (EApp (EVar "debugStringLit") (EVar "s"))))
(DFunDef false "pDebugStringLit" (PWild) (EApp (EVar "panic") (ELit (LString "debugStringLit: not a String"))))
(DTypeSig true "pDebugCharLit" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pDebugCharLit" ((PCon "VChar" (PVar "s"))) (EApp (EVar "VString") (EApp (EVar "debugCharLit") (EApp (EVar "unChar") (EApp (EVar "VChar") (EVar "s"))))))
(DFunDef false "pDebugCharLit" (PWild) (EApp (EVar "panic") (ELit (LString "debugCharLit: not a Char"))))
(DTypeSig true "pStringToFloat" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringToFloat" ((PCon "VString" (PVar "s"))) (EApp (EVar "optionToValue") (EApp (EApp (EVar "mapOption") (EVar "VFloat")) (EApp (EVar "stringToFloat") (EVar "s")))))
(DFunDef false "pStringToFloat" (PWild) (EApp (EVar "panic") (ELit (LString "stringToFloat: not a String"))))
(DTypeSig true "charPred" (TyFun (TyFun (TyCon "Char") (TyCon "Bool")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "charPred" ((PVar "f") (PCon "VChar" (PVar "s"))) (EApp (EVar "VBool") (EApp (EVar "f") (EApp (EVar "unChar") (EApp (EVar "VChar") (EVar "s"))))))
(DFunDef false "charPred" (PWild PWild) (EApp (EVar "panic") (ELit (LString "char predicate: not a Char"))))
(DTypeSig true "pCharToStr" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pCharToStr" ((PCon "VChar" (PVar "s"))) (EApp (EVar "VString") (EVar "s")))
(DFunDef false "pCharToStr" (PWild) (EApp (EVar "panic") (ELit (LString "charToStr: not a Char"))))
(DTypeSig true "pCharCode" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pCharCode" ((PCon "VChar" (PVar "s"))) (EApp (EVar "VInt") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "s"))))))
(DFunDef false "pCharCode" (PWild) (EApp (EVar "panic") (ELit (LString "charCode: not a Char"))))
(DTypeSig true "pCharFromCode" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pCharFromCode" ((PCon "VInt" (PVar "n"))) (EApp (EVar "optionToValue") (EApp (EApp (EVar "mapOption") (EVar "charToVChar")) (EApp (EVar "charFromCode") (EVar "n")))))
(DFunDef false "pCharFromCode" (PWild) (EApp (EVar "panic") (ELit (LString "charFromCode: not an Int"))))
(DTypeSig true "pCharToUpper" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pCharToUpper" ((PCon "VChar" (PVar "s"))) (EApp (EVar "VChar") (EApp (EVar "charToStr") (EApp (EVar "charToUpper") (EApp (EVar "unChar") (EApp (EVar "VChar") (EVar "s")))))))
(DFunDef false "pCharToUpper" (PWild) (EApp (EVar "panic") (ELit (LString "charToUpper: not a Char"))))
(DTypeSig true "pCharToLower" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pCharToLower" ((PCon "VChar" (PVar "s"))) (EApp (EVar "VChar") (EApp (EVar "charToStr") (EApp (EVar "charToLower") (EApp (EVar "unChar") (EApp (EVar "VChar") (EVar "s")))))))
(DFunDef false "pCharToLower" (PWild) (EApp (EVar "panic") (ELit (LString "charToLower: not a Char"))))
(DTypeSig true "pStringLength" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringLength" ((PCon "VString" (PVar "s"))) (EApp (EVar "VInt") (EApp (EVar "stringLength") (EVar "s"))))
(DFunDef false "pStringLength" (PWild) (EApp (EVar "panic") (ELit (LString "stringLength: not a String"))))
(DTypeSig true "pStringByteLength" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringByteLength" ((PCon "VString" (PVar "s"))) (EApp (EVar "VInt") (EApp (EVar "arrayLength") (EApp (EVar "stringToUtf8Bytes") (EVar "s")))))
(DFunDef false "pStringByteLength" (PWild) (EApp (EVar "panic") (ELit (LString "stringByteLength: not a String"))))
(DTypeSig true "pStringConcat" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringConcat" ((PCon "VList" (PVar "vs"))) (EApp (EVar "VString") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EVar "unString")) (EVar "vs")))))
(DFunDef false "pStringConcat" (PWild) (EApp (EVar "panic") (ELit (LString "stringConcat: not a List"))))
(DTypeSig true "pStringToChars" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringToChars" ((PCon "VString" (PVar "s"))) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "charToVChar")) (EApp (EMethodRef "toList") (EApp (EVar "stringToChars") (EVar "s")))))))
(DFunDef false "pStringToChars" (PWild) (EApp (EVar "panic") (ELit (LString "stringToChars: not a String"))))
(DTypeSig true "pStringFromChars" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringFromChars" ((PCon "VArray" (PVar "vs"))) (EApp (EVar "VString") (EApp (EVar "stringFromChars") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "unChar")) (EApp (EMethodRef "toList") (EVar "vs")))))))
(DFunDef false "pStringFromChars" (PWild) (EApp (EVar "panic") (ELit (LString "stringFromChars: not an Array"))))
(DTypeSig true "pStringToUtf8Bytes" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringToUtf8Bytes" ((PCon "VString" (PVar "s"))) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "VInt")) (EApp (EMethodRef "toList") (EApp (EVar "stringToUtf8Bytes") (EVar "s")))))))
(DFunDef false "pStringToUtf8Bytes" (PWild) (EApp (EVar "panic") (ELit (LString "stringToUtf8Bytes: not a String"))))
(DTypeSig true "pStringFromUtf8Bytes" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringFromUtf8Bytes" ((PCon "VArray" (PVar "vs"))) (EApp (EVar "VString") (EApp (EVar "stringFromUtf8Bytes") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "unInt")) (EApp (EMethodRef "toList") (EVar "vs")))))))
(DFunDef false "pStringFromUtf8Bytes" (PWild) (EApp (EVar "panic") (ELit (LString "stringFromUtf8Bytes: not an Array"))))
(DTypeSig true "pStringToUpper" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringToUpper" ((PCon "VString" (PVar "s"))) (EApp (EVar "VString") (EApp (EVar "stringToUpper") (EVar "s"))))
(DFunDef false "pStringToUpper" (PWild) (EApp (EVar "panic") (ELit (LString "stringToUpper: not a String"))))
(DTypeSig true "pStringToLower" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringToLower" ((PCon "VString" (PVar "s"))) (EApp (EVar "VString") (EApp (EVar "stringToLower") (EVar "s"))))
(DFunDef false "pStringToLower" (PWild) (EApp (EVar "panic") (ELit (LString "stringToLower: not a String"))))
(DTypeSig true "pStringCompare" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pStringCompare" ((PCon "VString" (PVar "a")) (PCon "VString" (PVar "b"))) (EApp (EVar "orderingToValue") (EApp (EApp (EVar "stringCompare") (EVar "a")) (EVar "b"))))
(DFunDef false "pStringCompare" (PWild PWild) (EApp (EVar "panic") (ELit (LString "stringCompare: not Strings"))))
(DTypeSig true "pStringIndexOf" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pStringIndexOf" ((PCon "VString" (PVar "needle")) (PCon "VString" (PVar "hay"))) (EApp (EVar "optionToValue") (EApp (EApp (EVar "mapOption") (EVar "VInt")) (EApp (EApp (EVar "stringIndexOf") (EVar "needle")) (EVar "hay")))))
(DFunDef false "pStringIndexOf" (PWild PWild) (EApp (EVar "panic") (ELit (LString "stringIndexOf: not Strings"))))
(DTypeSig true "pStringStartsWith" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pStringStartsWith" ((PCon "VString" (PVar "p")) (PCon "VString" (PVar "s"))) (EApp (EVar "VBool") (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EApp (EVar "stringLength") (EVar "p"))) (EVar "s")) (EVar "p"))))
(DFunDef false "pStringStartsWith" (PWild PWild) (EApp (EVar "panic") (ELit (LString "stringStartsWith: not Strings"))))
(DTypeSig true "pStringEndsWith" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pStringEndsWith" ((PCon "VString" (PVar "p")) (PCon "VString" (PVar "s"))) (EApp (EVar "VBool") (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EApp (EVar "stringLength") (EVar "s")) (EApp (EVar "stringLength") (EVar "p")))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")) (EVar "p"))))
(DFunDef false "pStringEndsWith" (PWild PWild) (EApp (EVar "panic") (ELit (LString "stringEndsWith: not Strings"))))
(DTypeSig true "pStringCountOccurrences" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pStringCountOccurrences" ((PCon "VString" (PVar "n")) (PCon "VString" (PVar "h"))) (EApp (EVar "VInt") (EApp (EApp (EVar "evalCountOcc") (EVar "n")) (EVar "h"))))
(DFunDef false "pStringCountOccurrences" (PWild PWild) (EApp (EVar "panic") (ELit (LString "stringCountOccurrences: not Strings"))))
(DTypeSig false "evalCountOcc" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "evalCountOcc" ((PVar "n") (PVar "h")) (EIf (EBinOp "==" (EVar "n") (ELit (LString ""))) (ELit (LInt 0)) (EApp (EApp (EApp (EVar "evalCountOccGo") (EVar "n")) (EVar "h")) (ELit (LInt 0)))))
(DTypeSig false "evalCountOccGo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "evalCountOccGo" ((PVar "n") (PVar "h") (PVar "acc")) (EMatch (EApp (EApp (EVar "stringIndexOf") (EVar "n")) (EVar "h")) (arm (PCon "None") () (EVar "acc")) (arm (PCon "Some" (PVar "i")) () (EApp (EApp (EApp (EVar "evalCountOccGo") (EVar "n")) (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (EApp (EVar "stringLength") (EVar "n")))) (EApp (EVar "stringLength") (EVar "h"))) (EVar "h"))) (EBinOp "+" (EVar "acc") (ELit (LInt 1)))))))
(DTypeSig true "pStringLastIndexOf" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pStringLastIndexOf" ((PCon "VString" (PVar "n")) (PCon "VString" (PVar "h"))) (EApp (EVar "optionToValue") (EApp (EApp (EVar "mapOption") (EVar "VInt")) (EApp (EApp (EVar "evalLastIndexOf") (EVar "n")) (EVar "h")))))
(DFunDef false "pStringLastIndexOf" (PWild PWild) (EApp (EVar "panic") (ELit (LString "stringLastIndexOf: not Strings"))))
(DTypeSig true "pStringToInt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringToInt" ((PCon "VString" (PVar "s"))) (EApp (EVar "optionToValue") (EApp (EApp (EVar "mapOption") (EVar "VInt")) (EApp (EVar "stringToInt") (EVar "s")))))
(DFunDef false "pStringToInt" (PWild) (EApp (EVar "panic") (ELit (LString "stringToInt: not a String"))))
(DTypeSig true "pStringReverse" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStringReverse" ((PCon "VString" (PVar "s"))) (EApp (EVar "VString") (EApp (EVar "stringReverse") (EVar "s"))))
(DFunDef false "pStringReverse" (PWild) (EApp (EVar "panic") (ELit (LString "stringReverse: not a String"))))
(DTypeSig true "pStringJoin" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pStringJoin" ((PCon "VString" (PVar "sep")) (PCon "VList" (PVar "vs"))) (EApp (EVar "VString") (EApp (EApp (EVar "stringJoin") (EVar "sep")) (EApp (EApp (EMethodRef "map") (EVar "unString")) (EVar "vs")))))
(DFunDef false "pStringJoin" (PWild PWild) (EApp (EVar "panic") (ELit (LString "stringJoin: bad operands"))))
(DTypeSig false "evalLastIndexOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "evalLastIndexOf" ((PVar "n") (PVar "h")) (EIf (EBinOp "==" (EVar "n") (ELit (LString ""))) (EApp (EVar "Some") (EApp (EVar "stringLength") (EVar "h"))) (EApp (EApp (EVar "stringLastIndexOf") (EVar "n")) (EVar "h"))))
(DTypeSig true "pStringSlice" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pStringSlice" ((PCon "VInt" (PVar "lo")) (PCon "VInt" (PVar "hi")) (PCon "VString" (PVar "s"))) (EApp (EVar "VString") (EApp (EApp (EApp (EVar "stringSlice") (EVar "lo")) (EVar "hi")) (EVar "s"))))
(DFunDef false "pStringSlice" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "stringSlice: bad operands"))))
(DTypeSig true "pStringCodepointAtByte" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pStringCodepointAtByte" ((PCon "VString" (PVar "s")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VInt") (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "b"))))
(DFunDef false "pStringCodepointAtByte" (PWild PWild) (EApp (EVar "panic") (ELit (LString "stringCodepointAtByte: bad operands"))))
(DTypeSig true "pStringFindBytesFrom" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pStringFindBytesFrom" ((PCon "VString" (PVar "n")) (PCon "VString" (PVar "h")) (PCon "VInt" (PVar "from"))) (EApp (EVar "VInt") (EApp (EApp (EApp (EVar "stringFindBytesFrom") (EVar "n")) (EVar "h")) (EVar "from"))))
(DFunDef false "pStringFindBytesFrom" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "stringFindBytesFrom: bad operands"))))
(DTypeSig false "isBoundary" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isBoundary" ((PVar "s") (PVar "at")) (EIf (EBinOp "||" (EBinOp "<" (EVar "at") (ELit (LInt 0))) (EBinOp ">" (EVar "at") (EApp (EVar "stringByteLength") (EVar "s")))) (EVar "False") (EIf (EBinOp "==" (EVar "at") (EApp (EVar "stringByteLength") (EVar "s"))) (EVar "True") (EIf (EVar "otherwise") (EMatch (EApp (EVar "charFromCode") (EBinOp "/" (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "at")) (ELit (LInt 8)))) (arm (PCon "Some" (PVar "c")) () (EBinOp "==" (EApp (EApp (EApp (EVar "stringFindBytesFrom") (EApp (EVar "charToStr") (EVar "c"))) (EVar "s")) (EVar "at")) (EVar "at"))) (arm (PCon "None") () (EVar "False"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "pStringSliceBytes" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pStringSliceBytes" ((PCon "VInt" (PVar "lo")) (PCon "VInt" (PVar "hi")) (PCon "VString" (PVar "s"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "<=" (EVar "lo") (EVar "hi")) (EApp (EApp (EVar "isBoundary") (EVar "s")) (EVar "lo"))) (EApp (EApp (EVar "isBoundary") (EVar "s")) (EVar "hi"))) (EApp (EVar "VString") (EApp (EApp (EApp (EVar "stringSliceBytes") (EVar "lo")) (EVar "hi")) (EVar "s"))) (EApp (EApp (EVar "runtimePanic") (EVar "EPanic")) (ELit (LString "stdlib/string.mdk sliceBetween: the cursors do not bound a slice of one string (offset out of range, reversed, or inside a character)")))))
(DFunDef false "pStringSliceBytes" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "stringSliceBytes: bad operands"))))
