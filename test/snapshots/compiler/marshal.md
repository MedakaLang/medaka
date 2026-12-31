# META
source_lines=87
stages=DESUGAR,MARK
# SOURCE
-- Between a host value and a `Value`: the curried forms that make a host function a
-- primitive, and the conversions the extern modules share.

import eval.value.{Value(..)}
import support.util.{mapOption}

-- A primitive takes its arguments one at a time.  Each function has the open row
-- `<e>`: a closed one, even an empty one, would fix the row of every `Value` in the
-- table it is listed in.
export
prim1 : (Value e -> <e> Value e) -> Value e
prim1 f = VPrim f

export
prim2 : (Value e -> Value e -> <e> Value e) -> Value e
prim2 f = VPrim (a => VPrim (b => f a b))

export
prim3 : (Value e -> Value e -> Value e -> <e> Value e) -> Value e
prim3 f = VPrim (a => VPrim (b => VPrim (c => f a b c)))

export
prim5 : (Value e -> Value e -> Value e -> Value e -> Value e -> <e> Value e) ->
  Value e
prim5 f =
  VPrim (a => VPrim (b => VPrim (c => VPrim (d => VPrim (x => f a b c d x)))))

-- An `Err` whose text begins with its token, as the native runtime builds it.
export
tokenErr : String -> String -> Value e
tokenErr token msg = VCon "Err" [VString "\{token}: \{msg}"]

export
unString : Value e -> String
unString (VString s) = s
unString _ = panic "expected a String"

export
unChar : Value e -> Char
unChar (VChar s) = arrayGetUnsafe 0 (stringToChars s)
unChar _ = panic "expected a Char"

export
orderingToValue : Ordering -> Value e
orderingToValue Lt = VCon "Lt" []
orderingToValue Eq = VCon "Eq" []
orderingToValue Gt = VCon "Gt" []

export
optionToValue : Option (Value e) -> Value e
optionToValue None = VCon "None" []
optionToValue (Some v) = VCon "Some" [v]

export
charToVChar : Char -> Value e
charToVChar c = VChar (charToStr c)

export
unInt : Value e -> Int
unInt (VInt n) = n
unInt _ = panic "unInt: not an Int"

export
resultToValue : Result String (Value e) -> Value e
resultToValue (Ok v) = VCon "Ok" [v]
resultToValue (Err m) = VCon "Err" [VString m]

export
unitResultToValue : Result String Unit -> Value e
unitResultToValue r = resultToValue (map (_ => VUnit) r)

export
vStringList : List String -> Value e
vStringList xs = VList (map VString xs)

export
vIntArray : Array Int -> Value e
vIntArray bs = VArray (arrayFromList (map VInt (toList bs)))

export
unIntArray : Value e -> Array Int
unIntArray (VArray vs) = arrayFromList (map unInt (toList vs))
unIntArray _ = panic "expected an Array of Int"

export
vOptionString : Option String -> Value e
vOptionString o = optionToValue (mapOption VString o)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("support" "util") ((mem "mapOption" false))))
(DTypeSig true "prim1" (TyFun (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "prim1" ((PVar "f")) (EApp (EVar "VPrim") (EVar "f")))
(DTypeSig true "prim2" (TyFun (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "prim2" ((PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "b")) (EApp (EApp (EVar "f") (EVar "a")) (EVar "b")))))))
(DTypeSig true "prim3" (TyFun (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "prim3" ((PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "b")) (EApp (EVar "VPrim") (ELam ((PVar "c")) (EApp (EApp (EApp (EVar "f") (EVar "a")) (EVar "b")) (EVar "c")))))))))
(DTypeSig true "prim5" (TyFun (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "prim5" ((PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "b")) (EApp (EVar "VPrim") (ELam ((PVar "c")) (EApp (EVar "VPrim") (ELam ((PVar "d")) (EApp (EVar "VPrim") (ELam ((PVar "x")) (EApp (EApp (EApp (EApp (EApp (EVar "f") (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d")) (EVar "x")))))))))))))
(DTypeSig true "tokenErr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "tokenErr" ((PVar "token") (PVar "msg")) (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VString") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "token"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "")))))))
(DTypeSig true "unString" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "String")))
(DFunDef false "unString" ((PCon "VString" (PVar "s"))) (EVar "s"))
(DFunDef false "unString" (PWild) (EApp (EVar "panic") (ELit (LString "expected a String"))))
(DTypeSig true "unChar" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Char")))
(DFunDef false "unChar" ((PCon "VChar" (PVar "s"))) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "s"))))
(DFunDef false "unChar" (PWild) (EApp (EVar "panic") (ELit (LString "expected a Char"))))
(DTypeSig true "orderingToValue" (TyFun (TyCon "Ordering") (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "orderingToValue" ((PCon "Lt")) (EApp (EApp (EVar "VCon") (ELit (LString "Lt"))) (EListLit)))
(DFunDef false "orderingToValue" ((PCon "Eq")) (EApp (EApp (EVar "VCon") (ELit (LString "Eq"))) (EListLit)))
(DFunDef false "orderingToValue" ((PCon "Gt")) (EApp (EApp (EVar "VCon") (ELit (LString "Gt"))) (EListLit)))
(DTypeSig true "optionToValue" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "optionToValue" ((PCon "None")) (EApp (EApp (EVar "VCon") (ELit (LString "None"))) (EListLit)))
(DFunDef false "optionToValue" ((PCon "Some" (PVar "v"))) (EApp (EApp (EVar "VCon") (ELit (LString "Some"))) (EListLit (EVar "v"))))
(DTypeSig true "charToVChar" (TyFun (TyCon "Char") (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "charToVChar" ((PVar "c")) (EApp (EVar "VChar") (EApp (EVar "charToStr") (EVar "c"))))
(DTypeSig true "unInt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Int")))
(DFunDef false "unInt" ((PCon "VInt" (PVar "n"))) (EVar "n"))
(DFunDef false "unInt" (PWild) (EApp (EVar "panic") (ELit (LString "unInt: not an Int"))))
(DTypeSig true "resultToValue" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "resultToValue" ((PCon "Ok" (PVar "v"))) (EApp (EApp (EVar "VCon") (ELit (LString "Ok"))) (EListLit (EVar "v"))))
(DFunDef false "resultToValue" ((PCon "Err" (PVar "m"))) (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VString") (EVar "m")))))
(DTypeSig true "unitResultToValue" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "unitResultToValue" ((PVar "r")) (EApp (EVar "resultToValue") (EApp (EApp (EVar "map") (ELam (PWild) (EVar "VUnit"))) (EVar "r"))))
(DTypeSig true "vStringList" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "vStringList" ((PVar "xs")) (EApp (EVar "VList") (EApp (EApp (EVar "map") (EVar "VString")) (EVar "xs"))))
(DTypeSig true "vIntArray" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "vIntArray" ((PVar "bs")) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "VInt")) (EApp (EVar "toList") (EVar "bs"))))))
(DTypeSig true "unIntArray" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "unIntArray" ((PCon "VArray" (PVar "vs"))) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "unInt")) (EApp (EVar "toList") (EVar "vs")))))
(DFunDef false "unIntArray" (PWild) (EApp (EVar "panic") (ELit (LString "expected an Array of Int"))))
(DTypeSig true "vOptionString" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "vOptionString" ((PVar "o")) (EApp (EVar "optionToValue") (EApp (EApp (EVar "mapOption") (EVar "VString")) (EVar "o"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("support" "util") ((mem "mapOption" false))))
(DTypeSig true "prim1" (TyFun (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "prim1" ((PVar "f")) (EApp (EVar "VPrim") (EVar "f")))
(DTypeSig true "prim2" (TyFun (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "prim2" ((PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "b")) (EApp (EApp (EVar "f") (EVar "a")) (EVar "b")))))))
(DTypeSig true "prim3" (TyFun (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "prim3" ((PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "b")) (EApp (EVar "VPrim") (ELam ((PVar "c")) (EApp (EApp (EApp (EVar "f") (EVar "a")) (EVar "b")) (EVar "c")))))))))
(DTypeSig true "prim5" (TyFun (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "prim5" ((PVar "f")) (EApp (EVar "VPrim") (ELam ((PVar "a")) (EApp (EVar "VPrim") (ELam ((PVar "b")) (EApp (EVar "VPrim") (ELam ((PVar "c")) (EApp (EVar "VPrim") (ELam ((PVar "d")) (EApp (EVar "VPrim") (ELam ((PVar "x")) (EApp (EApp (EApp (EApp (EApp (EVar "f") (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d")) (EVar "x")))))))))))))
(DTypeSig true "tokenErr" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "tokenErr" ((PVar "token") (PVar "msg")) (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VString") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "token"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "msg"))) (ELit (LString "")))))))
(DTypeSig true "unString" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "String")))
(DFunDef false "unString" ((PCon "VString" (PVar "s"))) (EVar "s"))
(DFunDef false "unString" (PWild) (EApp (EVar "panic") (ELit (LString "expected a String"))))
(DTypeSig true "unChar" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Char")))
(DFunDef false "unChar" ((PCon "VChar" (PVar "s"))) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "s"))))
(DFunDef false "unChar" (PWild) (EApp (EVar "panic") (ELit (LString "expected a Char"))))
(DTypeSig true "orderingToValue" (TyFun (TyCon "Ordering") (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "orderingToValue" ((PCon "Lt")) (EApp (EApp (EVar "VCon") (ELit (LString "Lt"))) (EListLit)))
(DFunDef false "orderingToValue" ((PCon "Eq")) (EApp (EApp (EVar "VCon") (ELit (LString "Eq"))) (EListLit)))
(DFunDef false "orderingToValue" ((PCon "Gt")) (EApp (EApp (EVar "VCon") (ELit (LString "Gt"))) (EListLit)))
(DTypeSig true "optionToValue" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "optionToValue" ((PCon "None")) (EApp (EApp (EVar "VCon") (ELit (LString "None"))) (EListLit)))
(DFunDef false "optionToValue" ((PCon "Some" (PVar "v"))) (EApp (EApp (EVar "VCon") (ELit (LString "Some"))) (EListLit (EVar "v"))))
(DTypeSig true "charToVChar" (TyFun (TyCon "Char") (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "charToVChar" ((PVar "c")) (EApp (EVar "VChar") (EApp (EVar "charToStr") (EVar "c"))))
(DTypeSig true "unInt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Int")))
(DFunDef false "unInt" ((PCon "VInt" (PVar "n"))) (EVar "n"))
(DFunDef false "unInt" (PWild) (EApp (EVar "panic") (ELit (LString "unInt: not an Int"))))
(DTypeSig true "resultToValue" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "resultToValue" ((PCon "Ok" (PVar "v"))) (EApp (EApp (EVar "VCon") (ELit (LString "Ok"))) (EListLit (EVar "v"))))
(DFunDef false "resultToValue" ((PCon "Err" (PVar "m"))) (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VString") (EVar "m")))))
(DTypeSig true "unitResultToValue" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "unitResultToValue" ((PVar "r")) (EApp (EVar "resultToValue") (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "VUnit"))) (EVar "r"))))
(DTypeSig true "vStringList" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "vStringList" ((PVar "xs")) (EApp (EVar "VList") (EApp (EApp (EMethodRef "map") (EVar "VString")) (EVar "xs"))))
(DTypeSig true "vIntArray" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "vIntArray" ((PVar "bs")) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "VInt")) (EApp (EMethodRef "toList") (EVar "bs"))))))
(DTypeSig true "unIntArray" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "unIntArray" ((PCon "VArray" (PVar "vs"))) (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "unInt")) (EApp (EMethodRef "toList") (EVar "vs")))))
(DFunDef false "unIntArray" (PWild) (EApp (EVar "panic") (ELit (LString "expected an Array of Int"))))
(DTypeSig true "vOptionString" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "vOptionString" ((PVar "o")) (EApp (EVar "optionToValue") (EApp (EApp (EVar "mapOption") (EVar "VString")) (EVar "o"))))
