# META
source_lines=50
stages=DESUGAR,MARK
# SOURCE
-- compiler/frontend/resolve_builtins.mdk - the types, constructors and effect
-- labels every module has without a declaration of them in source.

import support.util.{contains}
import frontend.name_scope.{BuiltinNames(..)}

export
builtInEffects : List String
builtInEffects = [
  "IO", "Rand", "Stdout", "Stderr", "Stdin", "Clock", "Env", "Exec", "Net",
  "FileRead", "FileWrite", "FileLink", "Signal", "FFI"
]

-- The names an angle bracket is most often written around by a reader of
-- `List<Int>`.
export
builtinTypeNames : List String
builtinTypeNames =
  ["Int", "Float", "String", "Bool", "Char", "Unit", "List", "Array", "Option"]

-- ── Primitives (hardcoded) ───────────────────────────────────────────────
export
isTupleCtorTyName : String -> Bool
isTupleCtorTyName n = contains n tupleCtorTyNames

-- Kept in sync with the parser's `tupleCtorTyName` and typecheck's
-- `tupleHeadTagTc`.  `bnTypes` lists the same set, so every tuple head takes the
-- reserved BUILTIN origin.
tupleCtorTyNames : List String
tupleCtorTyNames = ["__tuple2__", "__tuple3__", "__tuple4__", "__tuple5__"]

-- The constructors, type heads and effect labels the language provides.
export
builtinNames : BuiltinNames
builtinNames = BuiltinNames {
  bnCtors = primitiveConstructors,
  bnTypes = primitiveTypes ++ tupleCtorTyNames,
  bnLabels = builtInEffects,
}

export
primitiveTypes : List String
primitiveTypes = [
  "Int", "Float", "String", "Char", "Bool", "Unit", "List", "Ref", "Array",
  "ByteBlock", "U8", "U16", "U32", "U64", "I32", "I64"
]

export
primitiveConstructors : List String
primitiveConstructors = ["True", "False"]
# DESUGAR
(DUse false (UseGroup ("support" "util") ((mem "contains" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "BuiltinNames" true))))
(DTypeSig true "builtInEffects" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "builtInEffects" () (EListLit (ELit (LString "IO")) (ELit (LString "Rand")) (ELit (LString "Stdout")) (ELit (LString "Stderr")) (ELit (LString "Stdin")) (ELit (LString "Clock")) (ELit (LString "Env")) (ELit (LString "Exec")) (ELit (LString "Net")) (ELit (LString "FileRead")) (ELit (LString "FileWrite")) (ELit (LString "FileLink")) (ELit (LString "Signal")) (ELit (LString "FFI"))))
(DTypeSig true "builtinTypeNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "builtinTypeNames" () (EListLit (ELit (LString "Int")) (ELit (LString "Float")) (ELit (LString "String")) (ELit (LString "Bool")) (ELit (LString "Char")) (ELit (LString "Unit")) (ELit (LString "List")) (ELit (LString "Array")) (ELit (LString "Option"))))
(DTypeSig true "isTupleCtorTyName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTupleCtorTyName" ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "tupleCtorTyNames")))
(DTypeSig false "tupleCtorTyNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "tupleCtorTyNames" () (EListLit (ELit (LString "__tuple2__")) (ELit (LString "__tuple3__")) (ELit (LString "__tuple4__")) (ELit (LString "__tuple5__"))))
(DTypeSig true "builtinNames" (TyCon "BuiltinNames"))
(DFunDef false "builtinNames" () (ERecordCreate "BuiltinNames" ((fa "bnCtors" (EVar "primitiveConstructors")) (fa "bnTypes" (EBinOp "++" (EVar "primitiveTypes") (EVar "tupleCtorTyNames"))) (fa "bnLabels" (EVar "builtInEffects")))))
(DTypeSig true "primitiveTypes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "primitiveTypes" () (EListLit (ELit (LString "Int")) (ELit (LString "Float")) (ELit (LString "String")) (ELit (LString "Char")) (ELit (LString "Bool")) (ELit (LString "Unit")) (ELit (LString "List")) (ELit (LString "Ref")) (ELit (LString "Array")) (ELit (LString "ByteBlock")) (ELit (LString "U8")) (ELit (LString "U16")) (ELit (LString "U32")) (ELit (LString "U64")) (ELit (LString "I32")) (ELit (LString "I64"))))
(DTypeSig true "primitiveConstructors" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "primitiveConstructors" () (EListLit (ELit (LString "True")) (ELit (LString "False"))))
# MARK
(DUse false (UseGroup ("support" "util") ((mem "contains" false))))
(DUse false (UseGroup ("frontend" "name_scope") ((mem "BuiltinNames" true))))
(DTypeSig true "builtInEffects" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "builtInEffects" () (EListLit (ELit (LString "IO")) (ELit (LString "Rand")) (ELit (LString "Stdout")) (ELit (LString "Stderr")) (ELit (LString "Stdin")) (ELit (LString "Clock")) (ELit (LString "Env")) (ELit (LString "Exec")) (ELit (LString "Net")) (ELit (LString "FileRead")) (ELit (LString "FileWrite")) (ELit (LString "FileLink")) (ELit (LString "Signal")) (ELit (LString "FFI"))))
(DTypeSig true "builtinTypeNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "builtinTypeNames" () (EListLit (ELit (LString "Int")) (ELit (LString "Float")) (ELit (LString "String")) (ELit (LString "Bool")) (ELit (LString "Char")) (ELit (LString "Unit")) (ELit (LString "List")) (ELit (LString "Array")) (ELit (LString "Option"))))
(DTypeSig true "isTupleCtorTyName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isTupleCtorTyName" ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "tupleCtorTyNames")))
(DTypeSig false "tupleCtorTyNames" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "tupleCtorTyNames" () (EListLit (ELit (LString "__tuple2__")) (ELit (LString "__tuple3__")) (ELit (LString "__tuple4__")) (ELit (LString "__tuple5__"))))
(DTypeSig true "builtinNames" (TyCon "BuiltinNames"))
(DFunDef false "builtinNames" () (ERecordCreate "BuiltinNames" ((fa "bnCtors" (EVar "primitiveConstructors")) (fa "bnTypes" (EBinOp "++" (EVar "primitiveTypes") (EVar "tupleCtorTyNames"))) (fa "bnLabels" (EVar "builtInEffects")))))
(DTypeSig true "primitiveTypes" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "primitiveTypes" () (EListLit (ELit (LString "Int")) (ELit (LString "Float")) (ELit (LString "String")) (ELit (LString "Char")) (ELit (LString "Bool")) (ELit (LString "Unit")) (ELit (LString "List")) (ELit (LString "Ref")) (ELit (LString "Array")) (ELit (LString "ByteBlock")) (ELit (LString "U8")) (ELit (LString "U16")) (ELit (LString "U32")) (ELit (LString "U64")) (ELit (LString "I32")) (ELit (LString "I64"))))
(DTypeSig true "primitiveConstructors" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "primitiveConstructors" () (EListLit (ELit (LString "True")) (ELit (LString "False"))))
