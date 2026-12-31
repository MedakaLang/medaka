# META
source_lines=70
stages=DESUGAR,MARK
# SOURCE
-- A program's constructors as the evaluator reads them: the value each one builds,
-- the type that owns it, and the field order of a constructor with named fields.

import eval.value.{Value(..)}
import frontend.ast.{
  declaredRecordFieldOrders, ConPayload(..), Variant(..), Decl(..)
}
import list.{zip}
import support.ordmap.{OrdMap, omEmpty, omFromPairs, omLookup}
import support.util.{listLen, reverseL}

-- The type that owns each constructor.  A driver fills it before evaluation starts.
export
ctorToTypeRef : Ref (List (String, String))
ctorToTypeRef = Ref []

-- Each named-field constructor's field names, in declaration order.  A positional
-- constructor has no entry.  Read at every field access, so it is a map: a program
-- may declare hundreds.
export
ctorFieldOrdersRef : Ref (OrdMap (List String))
ctorFieldOrdersRef = Ref omEmpty

-- Reads the table off a program's declarations.  The first declaration of a
-- constructor name wins.
export
installCtorFieldOrders : List Decl -> Unit
installCtorFieldOrders decls =
  ctorFieldOrdersRef :=
    omFromPairs (reverseL (declaredRecordFieldOrders decls)) omEmpty

-- The fields of a positional VCon built by a named-field constructor, by name in
-- declaration order; `None` for a constructor `ctorFieldOrdersRef` does not hold.
export
namedCtorFields : String -> List (Value e) -> Option (List (String, Value e))
namedCtorFields ctor vals =
  map (order => zip order vals) (omLookup ctor !ctorFieldOrdersRef)

export
makeCtor : String -> Int -> Value e
makeCtor name arity = makeCtorGo name arity []

makeCtorGo : String -> Int -> List (Value e) -> Value e
makeCtorGo name arity acc
  | arity <= 0 = VCon name (reverseL acc)
  | otherwise = VPrim (v => makeCtorGo name (arity - 1) (v :: acc))

export
collectCtors : List Decl -> List (String, Value e)
collectCtors prog = flatMap ctorsOfDecl prog

ctorsOfDecl : Decl -> List (String, Value e)
ctorsOfDecl (DData { dataCtors = variants }) = map ctorEntry variants
ctorsOfDecl (DNewtype { newtypeCtor = con, newtypeFieldTy = fty }) =
  [ctorEntry (Variant con (ConPos [fty]))]
ctorsOfDecl (DAttrib _ d) = ctorsOfDecl d
ctorsOfDecl _ = []

ctorEntry : Variant -> (String, Value e)
ctorEntry (Variant n payload) = (n, makeCtor n (payloadArity payload))

payloadArity : ConPayload -> Int
payloadArity (ConPos tys) = listLen tys
payloadArity (ConNamed fs _) = listLen fs

-- `True`, `False` and `otherwise`, which a program with no prelude also uses.
export
boolSeeds : List (String, Value e)
boolSeeds =
  [("True", VBool True), ("False", VBool False), ("otherwise", VBool True)]
# DESUGAR
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "declaredRecordFieldOrders" false) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true))))
(DUse false (UseGroup ("list") ((mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "reverseL" false))))
(DTypeSig true "ctorToTypeRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "ctorToTypeRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "ctorFieldOrdersRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ctorFieldOrdersRef" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig true "installCtorFieldOrders" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))
(DFunDef false "installCtorFieldOrders" ((PVar "decls")) (EApp (EApp (EVar "$setRef") (EVar "ctorFieldOrdersRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EVar "declaredRecordFieldOrders") (EVar "decls")))) (EVar "omEmpty"))))
(DTypeSig true "namedCtorFields" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "namedCtorFields" ((PVar "ctor") (PVar "vals")) (EApp (EApp (EVar "map") (ELam ((PVar "order")) (EApp (EApp (EVar "zip") (EVar "order")) (EVar "vals")))) (EApp (EApp (EVar "omLookup") (EVar "ctor")) (EUnOp "!" (EVar "ctorFieldOrdersRef")))))
(DTypeSig true "makeCtor" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "makeCtor" ((PVar "name") (PVar "arity")) (EApp (EApp (EApp (EVar "makeCtorGo") (EVar "name")) (EVar "arity")) (EListLit)))
(DTypeSig false "makeCtorGo" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "makeCtorGo" ((PVar "name") (PVar "arity") (PVar "acc")) (EIf (EBinOp "<=" (EVar "arity") (ELit (LInt 0))) (EApp (EApp (EVar "VCon") (EVar "name")) (EApp (EVar "reverseL") (EVar "acc"))) (EIf (EVar "otherwise") (EApp (EVar "VPrim") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "makeCtorGo") (EVar "name")) (EBinOp "-" (EVar "arity") (ELit (LInt 1)))) (EBinOp "::" (EVar "v") (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "collectCtors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "collectCtors" ((PVar "prog")) (EApp (EApp (EVar "flatMap") (EVar "ctorsOfDecl")) (EVar "prog")))
(DTypeSig false "ctorsOfDecl" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "ctorsOfDecl" ((PRec "DData" ((rf "dataCtors" (PVar "variants"))) false)) (EApp (EApp (EVar "map") (EVar "ctorEntry")) (EVar "variants")))
(DFunDef false "ctorsOfDecl" ((PRec "DNewtype" ((rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fty"))) false)) (EListLit (EApp (EVar "ctorEntry") (EApp (EApp (EVar "Variant") (EVar "con")) (EApp (EVar "ConPos") (EListLit (EVar "fty")))))))
(DFunDef false "ctorsOfDecl" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ctorsOfDecl") (EVar "d")))
(DFunDef false "ctorsOfDecl" (PWild) (EListLit))
(DTypeSig false "ctorEntry" (TyFun (TyCon "Variant") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "ctorEntry" ((PCon "Variant" (PVar "n") (PVar "payload"))) (ETuple (EVar "n") (EApp (EApp (EVar "makeCtor") (EVar "n")) (EApp (EVar "payloadArity") (EVar "payload")))))
(DTypeSig false "payloadArity" (TyFun (TyCon "ConPayload") (TyCon "Int")))
(DFunDef false "payloadArity" ((PCon "ConPos" (PVar "tys"))) (EApp (EVar "listLen") (EVar "tys")))
(DFunDef false "payloadArity" ((PCon "ConNamed" (PVar "fs") PWild)) (EApp (EVar "listLen") (EVar "fs")))
(DTypeSig true "boolSeeds" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "boolSeeds" () (EListLit (ETuple (ELit (LString "True")) (EApp (EVar "VBool") (EVar "True"))) (ETuple (ELit (LString "False")) (EApp (EVar "VBool") (EVar "False"))) (ETuple (ELit (LString "otherwise")) (EApp (EVar "VBool") (EVar "True")))))
# MARK
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "declaredRecordFieldOrders" false) (mem "ConPayload" true) (mem "Variant" true) (mem "Decl" true))))
(DUse false (UseGroup ("list") ((mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "reverseL" false))))
(DTypeSig true "ctorToTypeRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "ctorToTypeRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "ctorFieldOrdersRef" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ctorFieldOrdersRef" () (EApp (EVar "Ref") (EVar "omEmpty")))
(DTypeSig true "installCtorFieldOrders" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "Unit")))
(DFunDef false "installCtorFieldOrders" ((PVar "decls")) (EApp (EApp (EVar "$setRef") (EVar "ctorFieldOrdersRef")) (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverseL") (EApp (EVar "declaredRecordFieldOrders") (EVar "decls")))) (EVar "omEmpty"))))
(DTypeSig true "namedCtorFields" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "namedCtorFields" ((PVar "ctor") (PVar "vals")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "order")) (EApp (EApp (EVar "zip") (EVar "order")) (EVar "vals")))) (EApp (EApp (EVar "omLookup") (EVar "ctor")) (EUnOp "!" (EVar "ctorFieldOrdersRef")))))
(DTypeSig true "makeCtor" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "makeCtor" ((PVar "name") (PVar "arity")) (EApp (EApp (EApp (EVar "makeCtorGo") (EVar "name")) (EVar "arity")) (EListLit)))
(DTypeSig false "makeCtorGo" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "makeCtorGo" ((PVar "name") (PVar "arity") (PVar "acc")) (EIf (EBinOp "<=" (EVar "arity") (ELit (LInt 0))) (EApp (EApp (EVar "VCon") (EVar "name")) (EApp (EVar "reverseL") (EVar "acc"))) (EIf (EVar "otherwise") (EApp (EVar "VPrim") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "makeCtorGo") (EVar "name")) (EBinOp "-" (EVar "arity") (ELit (LInt 1)))) (EBinOp "::" (EVar "v") (EVar "acc"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "collectCtors" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "collectCtors" ((PVar "prog")) (EApp (EApp (EDictApp "flatMap") (EVar "ctorsOfDecl")) (EVar "prog")))
(DTypeSig false "ctorsOfDecl" (TyFun (TyCon "Decl") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "ctorsOfDecl" ((PRec "DData" ((rf "dataCtors" (PVar "variants"))) false)) (EApp (EApp (EMethodRef "map") (EVar "ctorEntry")) (EVar "variants")))
(DFunDef false "ctorsOfDecl" ((PRec "DNewtype" ((rf "newtypeCtor" (PVar "con")) (rf "newtypeFieldTy" (PVar "fty"))) false)) (EListLit (EApp (EVar "ctorEntry") (EApp (EApp (EVar "Variant") (EVar "con")) (EApp (EVar "ConPos") (EListLit (EVar "fty")))))))
(DFunDef false "ctorsOfDecl" ((PCon "DAttrib" PWild (PVar "d"))) (EApp (EVar "ctorsOfDecl") (EVar "d")))
(DFunDef false "ctorsOfDecl" (PWild) (EListLit))
(DTypeSig false "ctorEntry" (TyFun (TyCon "Variant") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "ctorEntry" ((PCon "Variant" (PVar "n") (PVar "payload"))) (ETuple (EVar "n") (EApp (EApp (EVar "makeCtor") (EVar "n")) (EApp (EVar "payloadArity") (EVar "payload")))))
(DTypeSig false "payloadArity" (TyFun (TyCon "ConPayload") (TyCon "Int")))
(DFunDef false "payloadArity" ((PCon "ConPos" (PVar "tys"))) (EApp (EVar "listLen") (EVar "tys")))
(DFunDef false "payloadArity" ((PCon "ConNamed" (PVar "fs") PWild)) (EApp (EVar "listLen") (EVar "fs")))
(DTypeSig true "boolSeeds" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "boolSeeds" () (EListLit (ETuple (ELit (LString "True")) (EApp (EVar "VBool") (EVar "True"))) (ETuple (ELit (LString "False")) (EApp (EVar "VBool") (EVar "False"))) (ETuple (ELit (LString "otherwise")) (EApp (EVar "VBool") (EVar "True")))))
