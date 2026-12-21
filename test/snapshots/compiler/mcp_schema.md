# META
source_lines=22
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_schema.mdk — the JSON Schema of an MCP tool's arguments.
import json.{Json(..), jArray, jObject}

{- | An argument: its name, JSON type and description. -}
export
property : String -> String -> String -> (String, Json)
property name kind description = (
  name,
  jObject [("type", JString kind), ("description", JString description)],
)

{- | The schema of an arguments object with [properties], of which [required] must be
   given. -}
export
objectSchema : List (String, Json) -> List String -> Json
objectSchema properties required =
  jObject
    ([("type", JString "object"), ("properties", jObject properties)]
      ++ (if isEmpty required then
        []
      else
        [("required", jArray (map JString required))]))
# DESUGAR
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false))))
(DTypeSig true "property" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "property" ((PVar "name") (PVar "kind") (PVar "description")) (ETuple (EVar "name") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (EVar "kind"))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (EVar "description")))))))
(DTypeSig true "objectSchema" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Json"))))
(DFunDef false "objectSchema" ((PVar "properties") (PVar "required")) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EVar "properties")))) (EIf (EApp (EVar "isEmpty") (EVar "required")) (EListLit) (EListLit (ETuple (ELit (LString "required")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "required")))))))))
# MARK
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false))))
(DTypeSig true "property" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "property" ((PVar "name") (PVar "kind") (PVar "description")) (ETuple (EVar "name") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (EVar "kind"))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (EVar "description")))))))
(DTypeSig true "objectSchema" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Json"))))
(DFunDef false "objectSchema" ((PVar "properties") (PVar "required")) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EVar "properties")))) (EIf (EApp (EMethodRef "isEmpty") (EVar "required")) (EListLit) (EListLit (ETuple (ELit (LString "required")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "required")))))))))
