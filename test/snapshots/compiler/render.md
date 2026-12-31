# META
source_lines=76
stages=DESUGAR,MARK
# SOURCE
-- A value as text, as the evaluator's drivers and the REPL print it.

import eval.constructors.{namedCtorFields}
import eval.u64_halves as H
import eval.value.{Value(..)}
import support.util.{listLen, joinWith, startsWith}
import types.private_mangle.{displayCtorName}

export
ppValue : Value e -> String
ppValue value = renderValue (b => if b then "true" else "false") value

-- The evaluator's oracle output and source-facing sessions spell `Bool` differently.
export
renderValue : (Bool -> String) -> Value e -> String
renderValue _ (VInt n) = intToString n
renderValue _ (VFloat f) = floatToString f
renderValue _ (VString s) = s
renderValue _ (VChar c) = c
renderValue boolText (VBool b) = boolText b
renderValue _ VUnit = "()"
renderValue boolText (VTuple vs) =
  "(" ++ joinWith ", " (map (renderValue boolText) vs) ++ ")"
renderValue boolText (VList vs) =
  "[" ++ joinWith ", " (map (renderValue boolText) vs) ++ "]"
renderValue boolText (VArray vs) =
  "[|" ++ joinWith ", " (map (renderValue boolText) (toList vs)) ++ "|]"
-- Opaque: a byte block is a kernel with no rendering surface of its own, and the
-- native backend cannot print a cell at all (emitPrint panics on LTCon).  A
-- caller that wants bytes rendered goes through byteBlockToIntArray.
renderValue _ (VByteBlock b) = "<byteblock:\{intToString (arrayLength b)}>"
renderValue _ (VU64 hi lo) = H.toDecimal (hi, lo)
renderValue _ (VI64 hi lo) = H.toDecimalI64 (hi, lo)
renderValue _ (VCon name []) = displayCtorName name
renderValue boolText (VCon name vs) = match namedCtorFields name vs
  Some fields => ppRecord boolText name fields
  None => "\{displayCtorName name} \{joinSp (map (ppValueAtom boolText) vs)}"
renderValue boolText (VRecord name fields) = ppRecord boolText name fields
renderValue boolText (VRef cell) = "Ref(" ++ renderValue boolText !cell ++ ")"
renderValue _ (VClosure _ _ _ _) = "<closure>"
renderValue _ (VClosureF _ _ _) = "<closure>"
renderValue _ (VPrim _) = "<prim>"
renderValue _ (VMulti vs) = "<dispatch/" ++ intToString (listLen vs) ++ ">"
renderValue boolText (VTypedImpl t _ _ _ inner) =
  "<impl@\{t}:\{renderValue boolText inner}>"
renderValue _ (VThunk _) = "<thunk>"
renderValue _ VUninit = "<uninitialised>"
renderValue _ (VDict key _ _) = "<dict:" ++ key ++ ">"
renderValue _ VFallthrough = "<fallthrough>"

ppRecord : (Bool -> String) -> String -> List (String, Value e) -> String
ppRecord boolText name fields =
  "\{displayCtorName name} { \{joinWith ", " (map (ppField boolText) fields)} }"

ppField : (Bool -> String) -> (String, Value e) -> String
ppField boolText (k, v) = "\{k} = \{renderValue boolText v}"

-- Parenthesize a nested constructor argument the way the stdlib's `Display`
-- (`derivedDisplayWrap`) and `Debug` (`derivedDebugWrap`) do: constructor
-- applications, records, and negative numbers get parens; bracketed renderings
-- (tuples, lists) do not.
ppValueAtom : (Bool -> String) -> Value e -> String
ppValueAtom boolText (VCon name (x :: xs)) =
  "(" ++ renderValue boolText (VCon name (x :: xs)) ++ ")"
ppValueAtom boolText (VRecord name fields) =
  "(" ++ renderValue boolText (VRecord name fields) ++ ")"
ppValueAtom boolText v =
  let s = renderValue boolText v
  match v
    VInt _ if startsWith "-" s => "(" ++ s ++ ")"
    VFloat _ if startsWith "-" s => "(" ++ s ++ ")"
    VI64 _ _ if startsWith "-" s => "(" ++ s ++ ")"
    _ => s

joinSp : List String -> String
joinSp xs = joinWith " " xs
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "constructors") ((mem "namedCtorFields" false))))
(DUse false (UseAlias ("eval" "u64_halves") "H"))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "joinWith" false) (mem "startsWith" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "displayCtorName" false))))
(DTypeSig true "ppValue" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "String")))
(DFunDef false "ppValue" ((PVar "value")) (EApp (EApp (EVar "renderValue") (ELam ((PVar "b")) (EIf (EVar "b") (ELit (LString "true")) (ELit (LString "false"))))) (EVar "value")))
(DTypeSig true "renderValue" (TyFun (TyFun (TyCon "Bool") (TyCon "String")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "String"))))
(DFunDef false "renderValue" (PWild (PCon "VInt" (PVar "n"))) (EApp (EVar "intToString") (EVar "n")))
(DFunDef false "renderValue" (PWild (PCon "VFloat" (PVar "f"))) (EApp (EVar "floatToString") (EVar "f")))
(DFunDef false "renderValue" (PWild (PCon "VString" (PVar "s"))) (EVar "s"))
(DFunDef false "renderValue" (PWild (PCon "VChar" (PVar "c"))) (EVar "c"))
(DFunDef false "renderValue" ((PVar "boolText") (PCon "VBool" (PVar "b"))) (EApp (EVar "boolText") (EVar "b")))
(DFunDef false "renderValue" (PWild (PCon "VUnit")) (ELit (LString "()")))
(DFunDef false "renderValue" ((PVar "boolText") (PCon "VTuple" (PVar "vs"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EApp (EVar "renderValue") (EVar "boolText"))) (EVar "vs")))) (ELit (LString ")"))))
(DFunDef false "renderValue" ((PVar "boolText") (PCon "VList" (PVar "vs"))) (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EApp (EVar "renderValue") (EVar "boolText"))) (EVar "vs")))) (ELit (LString "]"))))
(DFunDef false "renderValue" ((PVar "boolText") (PCon "VArray" (PVar "vs"))) (EBinOp "++" (EBinOp "++" (ELit (LString "[|")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EApp (EVar "renderValue") (EVar "boolText"))) (EApp (EVar "toList") (EVar "vs"))))) (ELit (LString "|]"))))
(DFunDef false "renderValue" (PWild (PCon "VByteBlock" (PVar "b"))) (EBinOp "++" (EBinOp "++" (ELit (LString "<byteblock:")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "arrayLength") (EVar "b"))))) (ELit (LString ">"))))
(DFunDef false "renderValue" (PWild (PCon "VU64" (PVar "hi") (PVar "lo"))) (EApp (EVar "H.toDecimal") (ETuple (EVar "hi") (EVar "lo"))))
(DFunDef false "renderValue" (PWild (PCon "VI64" (PVar "hi") (PVar "lo"))) (EApp (EVar "H.toDecimalI64") (ETuple (EVar "hi") (EVar "lo"))))
(DFunDef false "renderValue" (PWild (PCon "VCon" (PVar "name") (PList))) (EApp (EVar "displayCtorName") (EVar "name")))
(DFunDef false "renderValue" ((PVar "boolText") (PCon "VCon" (PVar "name") (PVar "vs"))) (EMatch (EApp (EApp (EVar "namedCtorFields") (EVar "name")) (EVar "vs")) (arm (PCon "Some" (PVar "fields")) () (EApp (EApp (EApp (EVar "ppRecord") (EVar "boolText")) (EVar "name")) (EVar "fields"))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "displayCtorName") (EVar "name")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "joinSp") (EApp (EApp (EVar "map") (EApp (EVar "ppValueAtom") (EVar "boolText"))) (EVar "vs"))))) (ELit (LString ""))))))
(DFunDef false "renderValue" ((PVar "boolText") (PCon "VRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EApp (EVar "ppRecord") (EVar "boolText")) (EVar "name")) (EVar "fields")))
(DFunDef false "renderValue" ((PVar "boolText") (PCon "VRef" (PVar "cell"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Ref(")) (EApp (EApp (EVar "renderValue") (EVar "boolText")) (EUnOp "!" (EVar "cell")))) (ELit (LString ")"))))
(DFunDef false "renderValue" (PWild (PCon "VClosure" PWild PWild PWild PWild)) (ELit (LString "<closure>")))
(DFunDef false "renderValue" (PWild (PCon "VClosureF" PWild PWild PWild)) (ELit (LString "<closure>")))
(DFunDef false "renderValue" (PWild (PCon "VPrim" PWild)) (ELit (LString "<prim>")))
(DFunDef false "renderValue" (PWild (PCon "VMulti" (PVar "vs"))) (EBinOp "++" (EBinOp "++" (ELit (LString "<dispatch/")) (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "vs")))) (ELit (LString ">"))))
(DFunDef false "renderValue" ((PVar "boolText") (PCon "VTypedImpl" (PVar "t") PWild PWild PWild (PVar "inner"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "<impl@")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "renderValue") (EVar "boolText")) (EVar "inner")))) (ELit (LString ">"))))
(DFunDef false "renderValue" (PWild (PCon "VThunk" PWild)) (ELit (LString "<thunk>")))
(DFunDef false "renderValue" (PWild (PCon "VUninit")) (ELit (LString "<uninitialised>")))
(DFunDef false "renderValue" (PWild (PCon "VDict" (PVar "key") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "<dict:")) (EVar "key")) (ELit (LString ">"))))
(DFunDef false "renderValue" (PWild (PCon "VFallthrough")) (ELit (LString "<fallthrough>")))
(DTypeSig false "ppRecord" (TyFun (TyFun (TyCon "Bool") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyCon "String")))))
(DFunDef false "ppRecord" ((PVar "boolText") (PVar "name") (PVar "fields")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "displayCtorName") (EVar "name")))) (ELit (LString " { "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EApp (EVar "ppField") (EVar "boolText"))) (EVar "fields"))))) (ELit (LString " }"))))
(DTypeSig false "ppField" (TyFun (TyFun (TyCon "Bool") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "String"))))
(DFunDef false "ppField" ((PVar "boolText") (PTuple (PVar "k") (PVar "v"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "renderValue") (EVar "boolText")) (EVar "v")))) (ELit (LString ""))))
(DTypeSig false "ppValueAtom" (TyFun (TyFun (TyCon "Bool") (TyCon "String")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "String"))))
(DFunDef false "ppValueAtom" ((PVar "boolText") (PCon "VCon" (PVar "name") (PCons (PVar "x") (PVar "xs")))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "renderValue") (EVar "boolText")) (EApp (EApp (EVar "VCon") (EVar "name")) (EBinOp "::" (EVar "x") (EVar "xs"))))) (ELit (LString ")"))))
(DFunDef false "ppValueAtom" ((PVar "boolText") (PCon "VRecord" (PVar "name") (PVar "fields"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "renderValue") (EVar "boolText")) (EApp (EApp (EVar "VRecord") (EVar "name")) (EVar "fields")))) (ELit (LString ")"))))
(DFunDef false "ppValueAtom" ((PVar "boolText") (PVar "v")) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "renderValue") (EVar "boolText")) (EVar "v"))) (DoExpr (EMatch (EVar "v") (arm (PCon "VInt" PWild) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "s")))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")")))) (arm (PCon "VFloat" PWild) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "s")))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")")))) (arm (PCon "VI64" PWild PWild) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "s")))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")")))) (arm PWild () (EVar "s"))))))
(DTypeSig false "joinSp" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinSp" ((PVar "xs")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "xs")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "constructors") ((mem "namedCtorFields" false))))
(DUse false (UseAlias ("eval" "u64_halves") "H"))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "joinWith" false) (mem "startsWith" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "displayCtorName" false))))
(DTypeSig true "ppValue" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "String")))
(DFunDef false "ppValue" ((PVar "value")) (EApp (EApp (EVar "renderValue") (ELam ((PVar "b")) (EIf (EVar "b") (ELit (LString "true")) (ELit (LString "false"))))) (EVar "value")))
(DTypeSig true "renderValue" (TyFun (TyFun (TyCon "Bool") (TyCon "String")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "String"))))
(DFunDef false "renderValue" (PWild (PCon "VInt" (PVar "n"))) (EApp (EVar "intToString") (EVar "n")))
(DFunDef false "renderValue" (PWild (PCon "VFloat" (PVar "f"))) (EApp (EVar "floatToString") (EVar "f")))
(DFunDef false "renderValue" (PWild (PCon "VString" (PVar "s"))) (EVar "s"))
(DFunDef false "renderValue" (PWild (PCon "VChar" (PVar "c"))) (EVar "c"))
(DFunDef false "renderValue" ((PVar "boolText") (PCon "VBool" (PVar "b"))) (EApp (EVar "boolText") (EVar "b")))
(DFunDef false "renderValue" (PWild (PCon "VUnit")) (ELit (LString "()")))
(DFunDef false "renderValue" ((PVar "boolText") (PCon "VTuple" (PVar "vs"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "renderValue") (EVar "boolText"))) (EVar "vs")))) (ELit (LString ")"))))
(DFunDef false "renderValue" ((PVar "boolText") (PCon "VList" (PVar "vs"))) (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "renderValue") (EVar "boolText"))) (EVar "vs")))) (ELit (LString "]"))))
(DFunDef false "renderValue" ((PVar "boolText") (PCon "VArray" (PVar "vs"))) (EBinOp "++" (EBinOp "++" (ELit (LString "[|")) (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "renderValue") (EVar "boolText"))) (EApp (EMethodRef "toList") (EVar "vs"))))) (ELit (LString "|]"))))
(DFunDef false "renderValue" (PWild (PCon "VByteBlock" (PVar "b"))) (EBinOp "++" (EBinOp "++" (ELit (LString "<byteblock:")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "arrayLength") (EVar "b"))))) (ELit (LString ">"))))
(DFunDef false "renderValue" (PWild (PCon "VU64" (PVar "hi") (PVar "lo"))) (EApp (EVar "H.toDecimal") (ETuple (EVar "hi") (EVar "lo"))))
(DFunDef false "renderValue" (PWild (PCon "VI64" (PVar "hi") (PVar "lo"))) (EApp (EVar "H.toDecimalI64") (ETuple (EVar "hi") (EVar "lo"))))
(DFunDef false "renderValue" (PWild (PCon "VCon" (PVar "name") (PList))) (EApp (EVar "displayCtorName") (EVar "name")))
(DFunDef false "renderValue" ((PVar "boolText") (PCon "VCon" (PVar "name") (PVar "vs"))) (EMatch (EApp (EApp (EVar "namedCtorFields") (EVar "name")) (EVar "vs")) (arm (PCon "Some" (PVar "fields")) () (EApp (EApp (EApp (EVar "ppRecord") (EVar "boolText")) (EVar "name")) (EVar "fields"))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "displayCtorName") (EVar "name")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "joinSp") (EApp (EApp (EMethodRef "map") (EApp (EVar "ppValueAtom") (EVar "boolText"))) (EVar "vs"))))) (ELit (LString ""))))))
(DFunDef false "renderValue" ((PVar "boolText") (PCon "VRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EApp (EVar "ppRecord") (EVar "boolText")) (EVar "name")) (EVar "fields")))
(DFunDef false "renderValue" ((PVar "boolText") (PCon "VRef" (PVar "cell"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Ref(")) (EApp (EApp (EVar "renderValue") (EVar "boolText")) (EUnOp "!" (EVar "cell")))) (ELit (LString ")"))))
(DFunDef false "renderValue" (PWild (PCon "VClosure" PWild PWild PWild PWild)) (ELit (LString "<closure>")))
(DFunDef false "renderValue" (PWild (PCon "VClosureF" PWild PWild PWild)) (ELit (LString "<closure>")))
(DFunDef false "renderValue" (PWild (PCon "VPrim" PWild)) (ELit (LString "<prim>")))
(DFunDef false "renderValue" (PWild (PCon "VMulti" (PVar "vs"))) (EBinOp "++" (EBinOp "++" (ELit (LString "<dispatch/")) (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "vs")))) (ELit (LString ">"))))
(DFunDef false "renderValue" ((PVar "boolText") (PCon "VTypedImpl" (PVar "t") PWild PWild PWild (PVar "inner"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "<impl@")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "renderValue") (EVar "boolText")) (EVar "inner")))) (ELit (LString ">"))))
(DFunDef false "renderValue" (PWild (PCon "VThunk" PWild)) (ELit (LString "<thunk>")))
(DFunDef false "renderValue" (PWild (PCon "VUninit")) (ELit (LString "<uninitialised>")))
(DFunDef false "renderValue" (PWild (PCon "VDict" (PVar "key") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "<dict:")) (EVar "key")) (ELit (LString ">"))))
(DFunDef false "renderValue" (PWild (PCon "VFallthrough")) (ELit (LString "<fallthrough>")))
(DTypeSig false "ppRecord" (TyFun (TyFun (TyCon "Bool") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyCon "String")))))
(DFunDef false "ppRecord" ((PVar "boolText") (PVar "name") (PVar "fields")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "displayCtorName") (EVar "name")))) (ELit (LString " { "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EApp (EVar "ppField") (EVar "boolText"))) (EVar "fields"))))) (ELit (LString " }"))))
(DTypeSig false "ppField" (TyFun (TyFun (TyCon "Bool") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "String"))))
(DFunDef false "ppField" ((PVar "boolText") (PTuple (PVar "k") (PVar "v"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "renderValue") (EVar "boolText")) (EVar "v")))) (ELit (LString ""))))
(DTypeSig false "ppValueAtom" (TyFun (TyFun (TyCon "Bool") (TyCon "String")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "String"))))
(DFunDef false "ppValueAtom" ((PVar "boolText") (PCon "VCon" (PVar "name") (PCons (PVar "x") (PVar "xs")))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "renderValue") (EVar "boolText")) (EApp (EApp (EVar "VCon") (EVar "name")) (EBinOp "::" (EVar "x") (EVar "xs"))))) (ELit (LString ")"))))
(DFunDef false "ppValueAtom" ((PVar "boolText") (PCon "VRecord" (PVar "name") (PVar "fields"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EApp (EVar "renderValue") (EVar "boolText")) (EApp (EApp (EVar "VRecord") (EVar "name")) (EVar "fields")))) (ELit (LString ")"))))
(DFunDef false "ppValueAtom" ((PVar "boolText") (PVar "v")) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "renderValue") (EVar "boolText")) (EVar "v"))) (DoExpr (EMatch (EVar "v") (arm (PCon "VInt" PWild) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "s")))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")")))) (arm (PCon "VFloat" PWild) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "s")))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")")))) (arm (PCon "VI64" PWild PWild) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "s")))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "s")) (ELit (LString ")")))) (arm PWild () (EVar "s"))))))
(DTypeSig false "joinSp" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "joinSp" ((PVar "xs")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "xs")))
