# META
source_lines=86
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_schema.mdk — the JSON Schema of an MCP tool's arguments.
import json.{
  Json(..), asObject, asString, get, jArray, jObject, render, asArray
}
import list.{findMap}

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

{- | What is wrong with the arguments [args] under [schema]: the first argument the
   schema names whose value is of another JSON type than the one it declares. A
   `null` is not judged, and neither is an argument the schema does not name: a
   tool reads a `null` as an argument not given, or refuses it. -}
export
argumentFault : Json -> Json -> Option String
argumentFault schema args =
  findMap
    ((name, declared) => do
      value <- get name args
      kind <- andThen (get "type" declared) asString
      if value == JNull || hasKind declared kind value then
        None
      else
        Some
          "`\{name}` takes \{kindText declared kind}, and was given \{render value}")
    (option [] toList (andThen (get "properties" schema) asObject))

-- Whether [value] is of the JSON type [kind], which [declared] gives; an array's
-- elements are of the type its `items` give. A type this does not know admits
-- any value.
hasKind : Json -> String -> Json -> Bool
hasKind _ "string" (JString _) = True
hasKind _ "boolean" (JBool _) = True
hasKind _ "integer" (JInt _) = True
hasKind _ "object" (JObject _) = True
hasKind declared "array" (JArray items) = match itemKind declared
  Some kind => all (hasKind JNull kind) (toList items)
  None => True
hasKind _ kind _ =
  not (elem kind ["string", "boolean", "integer", "object", "array"])

itemKind : Json -> Option String
itemKind declared =
  andThen (andThen (get "items" declared) (get "type")) asString

kindText : Json -> String -> String
kindText declared "array" = match itemKind declared
  Some kind => "an array of \{kind}s"
  None => "an array"
kindText _ "integer" = "an integer"
kindText _ "object" = "an object"
kindText _ kind = "a \{kind}"

-- `paths` -> `List String`, or `None` if missing, not a JSON array, or
-- containing any non-string element — a malformed `paths` is reported as an
-- argument error, never silently dropped/skipped element-by-element.
export
pathsArg : Json -> Option (List String)
pathsArg args = do
  v <- get "paths" args
  do
    arr <- asArray v
    allJsonStrings (toList arr)

allJsonStrings : List Json -> Option (List String)
allJsonStrings [] = Some []
allJsonStrings (j :: rest) = match (asString j, allJsonStrings rest)
  (Some s, Some ss) => Some (s :: ss)
  _ => None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asObject" false) (mem "asString" false) (mem "get" false) (mem "jArray" false) (mem "jObject" false) (mem "render" false) (mem "asArray" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DTypeSig true "property" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "property" ((PVar "name") (PVar "kind") (PVar "description")) (ETuple (EVar "name") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (EVar "kind"))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (EVar "description")))))))
(DTypeSig true "objectSchema" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Json"))))
(DFunDef false "objectSchema" ((PVar "properties") (PVar "required")) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EVar "properties")))) (EIf (EApp (EVar "isEmpty") (EVar "required")) (EListLit) (EListLit (ETuple (ELit (LString "required")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EVar "required")))))))))
(DTypeSig true "argumentFault" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "argumentFault" ((PVar "schema") (PVar "args")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "name") (PVar "declared"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "name")) (EVar "args"))) (ELam ((PVar "value")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "type"))) (EVar "declared"))) (EVar "asString"))) (ELam ((PVar "kind")) (EIf (EBinOp "||" (EBinOp "==" (EVar "value") (EVar "JNull")) (EApp (EApp (EApp (EVar "hasKind") (EVar "declared")) (EVar "kind")) (EVar "value"))) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "kindText") (EVar "declared")) (EVar "kind")))) (ELit (LString ", and was given "))) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "value")))) (ELit (LString ""))))))))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EVar "toList")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "properties"))) (EVar "schema"))) (EVar "asObject")))))
(DTypeSig false "hasKind" (TyFun (TyCon "Json") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Bool")))))
(DFunDef false "hasKind" (PWild (PLit (LString "string")) (PCon "JString" PWild)) (EVar "True"))
(DFunDef false "hasKind" (PWild (PLit (LString "boolean")) (PCon "JBool" PWild)) (EVar "True"))
(DFunDef false "hasKind" (PWild (PLit (LString "integer")) (PCon "JInt" PWild)) (EVar "True"))
(DFunDef false "hasKind" (PWild (PLit (LString "object")) (PCon "JObject" PWild)) (EVar "True"))
(DFunDef false "hasKind" ((PVar "declared") (PLit (LString "array")) (PCon "JArray" (PVar "items"))) (EMatch (EApp (EVar "itemKind") (EVar "declared")) (arm (PCon "Some" (PVar "kind")) () (EApp (EApp (EVar "all") (EApp (EApp (EVar "hasKind") (EVar "JNull")) (EVar "kind"))) (EApp (EVar "toList") (EVar "items")))) (arm (PCon "None") () (EVar "True"))))
(DFunDef false "hasKind" (PWild (PVar "kind") PWild) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "kind")) (EListLit (ELit (LString "string")) (ELit (LString "boolean")) (ELit (LString "integer")) (ELit (LString "object")) (ELit (LString "array"))))))
(DTypeSig false "itemKind" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "itemKind" ((PVar "declared")) (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "andThen") (EApp (EApp (EVar "get") (ELit (LString "items"))) (EVar "declared"))) (EApp (EVar "get") (ELit (LString "type"))))) (EVar "asString")))
(DTypeSig false "kindText" (TyFun (TyCon "Json") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "kindText" ((PVar "declared") (PLit (LString "array"))) (EMatch (EApp (EVar "itemKind") (EVar "declared")) (arm (PCon "Some" (PVar "kind")) () (EBinOp "++" (EBinOp "++" (ELit (LString "an array of ")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString "s")))) (arm (PCon "None") () (ELit (LString "an array")))))
(DFunDef false "kindText" (PWild (PLit (LString "integer"))) (ELit (LString "an integer")))
(DFunDef false "kindText" (PWild (PLit (LString "object"))) (ELit (LString "an object")))
(DFunDef false "kindText" (PWild (PVar "kind")) (EBinOp "++" (EBinOp "++" (ELit (LString "a ")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))))
(DTypeSig true "pathsArg" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "pathsArg" ((PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "paths"))) (EVar "args"))) (ELam ((PVar "v")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asArray") (EVar "v"))) (ELam ((PVar "arr")) (EApp (EVar "allJsonStrings") (EApp (EVar "toList") (EVar "arr"))))))))
(DTypeSig false "allJsonStrings" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "allJsonStrings" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "allJsonStrings" ((PCons (PVar "j") (PVar "rest"))) (EMatch (ETuple (EApp (EVar "asString") (EVar "j")) (EApp (EVar "allJsonStrings") (EVar "rest"))) (arm (PTuple (PCon "Some" (PVar "s")) (PCon "Some" (PVar "ss"))) () (EApp (EVar "Some") (EBinOp "::" (EVar "s") (EVar "ss")))) (arm PWild () (EVar "None"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "asObject" false) (mem "asString" false) (mem "get" false) (mem "jArray" false) (mem "jObject" false) (mem "render" false) (mem "asArray" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false))))
(DTypeSig true "property" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Json"))))))
(DFunDef false "property" ((PVar "name") (PVar "kind") (PVar "description")) (ETuple (EVar "name") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (EVar "kind"))) (ETuple (ELit (LString "description")) (EApp (EVar "JString") (EVar "description")))))))
(DTypeSig true "objectSchema" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Json"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Json"))))
(DFunDef false "objectSchema" ((PVar "properties") (PVar "required")) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "type")) (EApp (EVar "JString") (ELit (LString "object")))) (ETuple (ELit (LString "properties")) (EApp (EVar "jObject") (EVar "properties")))) (EIf (EApp (EMethodRef "isEmpty") (EVar "required")) (EListLit) (EListLit (ETuple (ELit (LString "required")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EVar "required")))))))))
(DTypeSig true "argumentFault" (TyFun (TyCon "Json") (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "argumentFault" ((PVar "schema") (PVar "args")) (EApp (EApp (EVar "findMap") (ELam ((PTuple (PVar "name") (PVar "declared"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "name")) (EVar "args"))) (ELam ((PVar "value")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "type"))) (EVar "declared"))) (EVar "asString"))) (ELam ((PVar "kind")) (EIf (EBinOp "||" (EBinOp "==" (EVar "value") (EVar "JNull")) (EApp (EApp (EApp (EVar "hasKind") (EVar "declared")) (EVar "kind")) (EVar "value"))) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "` takes "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "kindText") (EVar "declared")) (EVar "kind")))) (ELit (LString ", and was given "))) (EApp (EVar "$core.display") (EApp (EVar "render") (EVar "value")))) (ELit (LString ""))))))))))) (EApp (EApp (EApp (EVar "option") (EListLit)) (EMethodRef "toList")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "properties"))) (EVar "schema"))) (EVar "asObject")))))
(DTypeSig false "hasKind" (TyFun (TyCon "Json") (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Bool")))))
(DFunDef false "hasKind" (PWild (PLit (LString "string")) (PCon "JString" PWild)) (EVar "True"))
(DFunDef false "hasKind" (PWild (PLit (LString "boolean")) (PCon "JBool" PWild)) (EVar "True"))
(DFunDef false "hasKind" (PWild (PLit (LString "integer")) (PCon "JInt" PWild)) (EVar "True"))
(DFunDef false "hasKind" (PWild (PLit (LString "object")) (PCon "JObject" PWild)) (EVar "True"))
(DFunDef false "hasKind" ((PVar "declared") (PLit (LString "array")) (PCon "JArray" (PVar "items"))) (EMatch (EApp (EVar "itemKind") (EVar "declared")) (arm (PCon "Some" (PVar "kind")) () (EApp (EApp (EDictApp "all") (EApp (EApp (EVar "hasKind") (EVar "JNull")) (EVar "kind"))) (EApp (EMethodRef "toList") (EVar "items")))) (arm (PCon "None") () (EVar "True"))))
(DFunDef false "hasKind" (PWild (PVar "kind") PWild) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "kind")) (EListLit (ELit (LString "string")) (ELit (LString "boolean")) (ELit (LString "integer")) (ELit (LString "object")) (ELit (LString "array"))))))
(DTypeSig false "itemKind" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "itemKind" ((PVar "declared")) (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EMethodRef "andThen") (EApp (EApp (EVar "get") (ELit (LString "items"))) (EVar "declared"))) (EApp (EVar "get") (ELit (LString "type"))))) (EVar "asString")))
(DTypeSig false "kindText" (TyFun (TyCon "Json") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "kindText" ((PVar "declared") (PLit (LString "array"))) (EMatch (EApp (EVar "itemKind") (EVar "declared")) (arm (PCon "Some" (PVar "kind")) () (EBinOp "++" (EBinOp "++" (ELit (LString "an array of ")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString "s")))) (arm (PCon "None") () (ELit (LString "an array")))))
(DFunDef false "kindText" (PWild (PLit (LString "integer"))) (ELit (LString "an integer")))
(DFunDef false "kindText" (PWild (PLit (LString "object"))) (ELit (LString "an object")))
(DFunDef false "kindText" (PWild (PVar "kind")) (EBinOp "++" (EBinOp "++" (ELit (LString "a ")) (EApp (EVar "$core.display") (EVar "kind"))) (ELit (LString ""))))
(DTypeSig true "pathsArg" (TyFun (TyCon "Json") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "pathsArg" ((PVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (ELit (LString "paths"))) (EVar "args"))) (ELam ((PVar "v")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "asArray") (EVar "v"))) (ELam ((PVar "arr")) (EApp (EVar "allJsonStrings") (EApp (EMethodRef "toList") (EVar "arr"))))))))
(DTypeSig false "allJsonStrings" (TyFun (TyApp (TyCon "List") (TyCon "Json")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "allJsonStrings" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "allJsonStrings" ((PCons (PVar "j") (PVar "rest"))) (EMatch (ETuple (EApp (EVar "asString") (EVar "j")) (EApp (EVar "allJsonStrings") (EVar "rest"))) (arm (PTuple (PCon "Some" (PVar "s")) (PCon "Some" (PVar "ss"))) () (EApp (EVar "Some") (EBinOp "::" (EVar "s") (EVar "ss")))) (arm PWild () (EVar "None"))))
