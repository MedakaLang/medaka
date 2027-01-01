# META
source_lines=113
stages=DESUGAR,MARK
# SOURCE
{- | Builders that turn application values into JSON values.

   A constructor of `Json` encodes one value. This module encodes the shapes
   around it: `nullable` turns an absent value into null, `list` and `array`
   encode each element of a sequence, and `fromMap` encodes a `Map` with text
   keys as an object.

   `object` builds an object from members. A member made by `optionalField`
   is left out of the object when its value is `None`, where `nullable`
   would write a null:

   ```medaka
   import json.{Json(..)}
   import json.encoder.{field, list, object, optionalField}

   data User = User { name : String, email : Option String, tags : List String }

   userJson : User -> Json
   userJson u = object [
     field "name" (JString u.name),
     optionalField "email" JString u.email,
     field "tags" (list JString u.tags),
   ]
   ```

   The module `json` turns the result into text. -}

import json.{Json(..)}
import list.{filterMap}
import map.{Map, entries}

{- | The JSON value for a value that may be absent: `None` is null.

   > nullable JInt (Some 3)
   3
   > nullable JInt None
   null -}
export
nullable : (a -> <e> Json) -> Option a -> <e> Json
nullable _ None = JNull
nullable encode (Some value) = encode value

{- | A JSON array of the elements of a list, each encoded by the function.

   > list JString ["a", "b"]
   ["a","b"]
   > list (nullable JInt) [Some 1, None]
   [1,null] -}
export
list : (a -> <e> Json) -> List a -> <e> Json
list encode xs = JArray (arrayFromList (map encode xs))

{- | A JSON array of the elements of an array, each encoded by the function.

   > array JInt (arrayFromList [1, 2, 3])
   [1,2,3] -}
export
array : (a -> <e> Json) -> Array a -> <e> Json
array encode xs = JArray (map encode xs)

{- | A JSON object with one member for each key of a map, in the order of
   the keys.

   > fromMap JInt (Map.fromList [("b", 2), ("a", 1)])
   {"a":1,"b":2} -}
export
fromMap : (v -> <e> Json) -> Map String v -> <e> Json
fromMap encode m =
  JObject
    (arrayFromList (map ((key, value) => (key, encode value)) (entries m)))

{- | One member of an object under construction, which may be left out.

   `field` makes a member that is always written and `optionalField` one
   that is written only when it has a value. `object` puts members
   together. -}
export data Member = Member (Option (String, Json)) deriving (Eq, Debug)

{- | A member that is always written.

   > object [field "id" (JInt 7), field "name" (JString "Ada")]
   {"id":7,"name":"Ada"} -}
export
field : String -> Json -> Member
field key value = Member (Some (key, value))

{- | A member that is written when the value is `Some` and left out when it
   is `None`.

   To write a null for an absent value, use `field` with `nullable`.

   > object [optionalField "note" JString (Some "hi")]
   {"note":"hi"}
   > object [optionalField "note" JString None]
   {} -}
export
optionalField : String -> (a -> <e> Json) -> Option a -> <e> Member
optionalField _ _ None = Member None
optionalField key encode (Some value) = Member (Some (key, encode value))

-- The key and value of a member, or `None` for one that is left out.
written : Member -> Option (String, Json)
written (Member pair) = pair

{- | A JSON object of the members that are written, in the order given.

   A key given twice is written twice.

   > object [field "id" (JInt 7), optionalField "note" JString None, field "ok" (JBool True)]
   {"id":7,"ok":true} -}
export
object : List Member -> Json
object members = JObject (arrayFromList (filterMap written members))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true))))
(DUse false (UseGroup ("list") ((mem "filterMap" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "entries" false))))
(DTypeSig true "nullable" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Json"))) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Json")))))
(DFunDef false "nullable" (PWild (PCon "None")) (EVar "JNull"))
(DFunDef false "nullable" ((PVar "encode") (PCon "Some" (PVar "value"))) (EApp (EVar "encode") (EVar "value")))
(DTypeSig true "list" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Json"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Json")))))
(DFunDef false "list" ((PVar "encode") (PVar "xs")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "encode")) (EVar "xs")))))
(DTypeSig true "array" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Json"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Json")))))
(DFunDef false "array" ((PVar "encode") (PVar "xs")) (EApp (EVar "JArray") (EApp (EApp (EVar "map") (EVar "encode")) (EVar "xs"))))
(DTypeSig true "fromMap" (TyFun (TyFun (TyVar "v") (TyEffect () (Some "e") (TyCon "Json"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyVar "v")) (TyEffect () (Some "e") (TyCon "Json")))))
(DFunDef false "fromMap" ((PVar "encode") (PVar "m")) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "key") (PVar "value"))) (ETuple (EVar "key") (EApp (EVar "encode") (EVar "value"))))) (EApp (EVar "entries") (EVar "m"))))))
(DData Abstract "Member" () ((variant "Member" (ConPos (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Json")))))) ())
(DImpl true "Eq" ((TyCon "Member")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Member" (PVar "$der$a0")) (PCon "Member" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "Member")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Member" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Member ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "field" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Member"))))
(DFunDef false "field" ((PVar "key") (PVar "value")) (EApp (EVar "Member") (EApp (EVar "Some") (ETuple (EVar "key") (EVar "value")))))
(DTypeSig true "optionalField" (TyFun (TyCon "String") (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Json"))) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Member"))))))
(DFunDef false "optionalField" (PWild PWild (PCon "None")) (EApp (EVar "Member") (EVar "None")))
(DFunDef false "optionalField" ((PVar "key") (PVar "encode") (PCon "Some" (PVar "value"))) (EApp (EVar "Member") (EApp (EVar "Some") (ETuple (EVar "key") (EApp (EVar "encode") (EVar "value"))))))
(DTypeSig false "written" (TyFun (TyCon "Member") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "written" ((PCon "Member" (PVar "pair"))) (EVar "pair"))
(DTypeSig true "object" (TyFun (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Json")))
(DFunDef false "object" ((PVar "members")) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "filterMap") (EVar "written")) (EVar "members")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true))))
(DUse false (UseGroup ("list") ((mem "filterMap" false))))
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "entries" false))))
(DTypeSig true "nullable" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Json"))) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Json")))))
(DFunDef false "nullable" (PWild (PCon "None")) (EVar "JNull"))
(DFunDef false "nullable" ((PVar "encode") (PCon "Some" (PVar "value"))) (EApp (EVar "encode") (EVar "value")))
(DTypeSig true "list" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Json"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Json")))))
(DFunDef false "list" ((PVar "encode") (PVar "xs")) (EApp (EVar "JArray") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "encode")) (EVar "xs")))))
(DTypeSig true "array" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Json"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Json")))))
(DFunDef false "array" ((PVar "encode") (PVar "xs")) (EApp (EVar "JArray") (EApp (EApp (EMethodRef "map") (EVar "encode")) (EVar "xs"))))
(DTypeSig true "fromMap" (TyFun (TyFun (TyVar "v") (TyEffect () (Some "e") (TyCon "Json"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyVar "v")) (TyEffect () (Some "e") (TyCon "Json")))))
(DFunDef false "fromMap" ((PVar "encode") (PVar "m")) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "key") (PVar "value"))) (ETuple (EVar "key") (EApp (EVar "encode") (EVar "value"))))) (EApp (EVar "entries") (EVar "m"))))))
(DData Abstract "Member" () ((variant "Member" (ConPos (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Json")))))) ())
(DImpl true "Eq" ((TyCon "Member")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Member" (PVar "$der$a0")) (PCon "Member" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "Member")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Member" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Member ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "field" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyCon "Member"))))
(DFunDef false "field" ((PVar "key") (PVar "value")) (EApp (EVar "Member") (EApp (EVar "Some") (ETuple (EVar "key") (EVar "value")))))
(DTypeSig true "optionalField" (TyFun (TyCon "String") (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Json"))) (TyFun (TyApp (TyCon "Option") (TyVar "a")) (TyEffect () (Some "e") (TyCon "Member"))))))
(DFunDef false "optionalField" (PWild PWild (PCon "None")) (EApp (EVar "Member") (EVar "None")))
(DFunDef false "optionalField" ((PVar "key") (PVar "encode") (PCon "Some" (PVar "value"))) (EApp (EVar "Member") (EApp (EVar "Some") (ETuple (EVar "key") (EApp (EVar "encode") (EVar "value"))))))
(DTypeSig false "written" (TyFun (TyCon "Member") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Json")))))
(DFunDef false "written" ((PCon "Member" (PVar "pair"))) (EVar "pair"))
(DTypeSig true "object" (TyFun (TyApp (TyCon "List") (TyCon "Member")) (TyCon "Json")))
(DFunDef false "object" ((PVar "members")) (EApp (EVar "JObject") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "filterMap") (EVar "written")) (EVar "members")))))
