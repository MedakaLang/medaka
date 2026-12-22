# META
source_lines=142
stages=DESUGAR,MARK
# SOURCE
-- Tests for the JSON builders in `stdlib/json/encoder.mdk`.

import json.{Json(..), jArray, jObject, parse, render}
import json.decoder as D
import json.encoder.{
  array, field, fromMap, list, nullable, object, optionalField
}
import list.{filterMap}
import map.{Map}
import test.{expectAll, expectEqual}

-- # nullable, list, array

test "nullable writes null for None and the encoded value for Some" = expectAll
  [
    expectEqual JNull (nullable JString None),
    expectEqual (JString "x") (nullable JString (Some "x")),
    expectEqual (jArray [JInt 1]) (nullable (list JInt) (Some [1])),
  ]

test "list and array encode each element in order" = expectAll [
  expectEqual (jArray []) (list JInt []),
  expectEqual (jArray [JInt 1, JInt 2, JInt 3]) (list JInt [1, 2, 3]),
  expectEqual
    (jArray [jArray [JInt 1], jArray []])
    (list (list JInt) [[1], []]),
  expectEqual (jArray []) (array JBool (arrayFromList [])),
  expectEqual
    (jArray [JBool True, JBool False])
    (array JBool (arrayFromList [True, False])),
  expectEqual "[1.5,null]" (render (list (nullable JFloat) [Some 1.5, None])),
]

prop "list is jArray of the mapped elements" (xs : List Int) =
  list JInt xs == jArray (map JInt xs)
    && array JInt (arrayFromList xs) == list JInt xs

prop "an encoded list of text parses back from its rendered text" (xs : List String) =
  parse (render (list JString xs)) == Ok (list JString xs)

-- Records each element it encodes, newest first.
noting : Ref (List Int) -> Int -> Json
noting seen x =
  seen := x :: !seen
  JInt x

test "the encoder runs once for each element, from the left" =
  let seen = Ref []
  let encoded = list (noting seen) [1, 2, 3]
  expectEqual (jArray [JInt 1, JInt 2, JInt 3], [3, 2, 1]) (encoded, !seen)

-- # fromMap

test "fromMap writes one member for each key, in key order" = expectAll [
  expectEqual (jObject []) (fromMap JInt (Map.fromList [])),
  expectEqual
    (jObject [("a", JInt 1), ("b", JInt 2), ("c", JInt 3)])
    (fromMap JInt (Map.fromList [("c", 3), ("a", 1), ("b", 2)])),
  expectEqual
    "{\"k\":[1,2]}"
    (render (fromMap (list JInt) (Map.fromList [("k", [1, 2])]))),
]

-- # object

test "object keeps the order of its members and leaves out the absent ones" = expectAll
  [
    expectEqual (jObject []) (object []),
    expectEqual
      (jObject [("b", JInt 2), ("a", JInt 1)])
      (object [field "b" (JInt 2), field "a" (JInt 1)]),
    expectEqual
      (jObject [("id", JInt 7), ("ok", JBool True)])
      (object [
        field "id" (JInt 7),
        optionalField "note" JString None,
        field "ok" (JBool True),
      ]),
    expectEqual
      (jObject [])
      (object [optionalField "a" JInt None, optionalField "b" JInt None]),
    expectEqual
      (jObject [("a", JInt 1)])
      (object [optionalField "a" JInt (Some 1), optionalField "b" JInt None]),
  ]

test "a null member is written, where an absent one is not" = expectAll [
  expectEqual
    "{\"result\":null}"
    (render (object [field "result" (nullable JInt None)])),
  expectEqual "{}" (render (object [optionalField "result" JInt None])),
  expectEqual "{\"result\":null}" (render (object [field "result" JNull])),
]

test "a key given twice is written twice" =
  expectEqual
    (jObject [("a", JInt 1), ("a", JInt 2)])
    (object [field "a" (JInt 1), optionalField "a" JInt (Some 2)])

test "members nest" =
  expectEqual
    "{\"user\":{\"name\":\"Ada\",\"tags\":[\"x\"]},\"n\":1}"
    (render
      (object [
        field
          "user"
          (object [
            field "name" (JString "Ada"),
            field "tags" (list JString ["x"]),
          ]),
        field "n" (JInt 1),
      ]))

prop "object of fields is jObject of the pairs" (ns : List Int) =
  let pairs = map (n => (intToString n, JInt n)) ns
  object (map ((key, value) => field key value) pairs) == jObject pairs

prop "object writes exactly the members that have a value" (xs : List (Option Int)) =
  object (map (x => optionalField "k" JInt x) xs)
    == jObject (map (n => ("k", JInt n)) (filterMap (x => x) xs))

-- # With the decoder

test "the decoder's optionalField and nullable read back what the encoder's write" =
  let present = object [
    optionalField "email" JString (Some "a@b.c"),
    field "age" (nullable JInt None),
  ]
  let absent = object [
    optionalField "email" JString None,
    field "age" (nullable JInt (Some 9)),
  ]
  expectAll [
    expectEqual
      (Ok (Some "a@b.c"))
      (D.decode (D.optionalField "email" D.string) present),
    expectEqual (Ok None) (D.decode (D.optionalField "email" D.string) absent),
    expectEqual (Ok None) (D.decode (D.field "age" (D.nullable D.int)) present),
    expectEqual
      (Ok (Some 9))
      (D.decode (D.field "age" (D.nullable D.int)) absent),
  ]
# DESUGAR
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "parse" false) (mem "render" false))))
(DUse false (UseAlias ("json" "decoder") "D"))
(DUse false (UseGroup ("json" "encoder") ((mem "array" false) (mem "field" false) (mem "fromMap" false) (mem "list" false) (mem "nullable" false) (mem "object" false) (mem "optionalField" false))))
(DUse false (UseGroup ("list") ((mem "filterMap" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTest false "nullable writes null for None and the encoded value for Some" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "JNull")) (EApp (EApp (EVar "nullable") (EVar "JString")) (EVar "None"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "JString") (ELit (LString "x")))) (EApp (EApp (EVar "nullable") (EVar "JString")) (EApp (EVar "Some") (ELit (LString "x"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1)))))) (EApp (EApp (EVar "nullable") (EApp (EVar "list") (EVar "JInt"))) (EApp (EVar "Some") (EListLit (ELit (LInt 1)))))))))
(DTest false "list and array encode each element in order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "jArray") (EListLit))) (EApp (EApp (EVar "list") (EVar "JInt")) (EListLit))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))) (EApp (EVar "JInt") (ELit (LInt 2))) (EApp (EVar "JInt") (ELit (LInt 3)))))) (EApp (EApp (EVar "list") (EVar "JInt")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jArray") (EListLit (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))))) (EApp (EVar "jArray") (EListLit))))) (EApp (EApp (EVar "list") (EApp (EVar "list") (EVar "JInt"))) (EListLit (EListLit (ELit (LInt 1))) (EListLit)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jArray") (EListLit))) (EApp (EApp (EVar "array") (EVar "JBool")) (EApp (EVar "arrayFromList") (EListLit)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jArray") (EListLit (EApp (EVar "JBool") (EVar "True")) (EApp (EVar "JBool") (EVar "False"))))) (EApp (EApp (EVar "array") (EVar "JBool")) (EApp (EVar "arrayFromList") (EListLit (EVar "True") (EVar "False"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "[1.5,null]"))) (EApp (EVar "render") (EApp (EApp (EVar "list") (EApp (EVar "nullable") (EVar "JFloat"))) (EListLit (EApp (EVar "Some") (ELit (LFloat 1.5))) (EVar "None"))))))))
(DProp false "list is jArray of the mapped elements" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "list") (EVar "JInt")) (EVar "xs")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JInt")) (EVar "xs")))) (EBinOp "==" (EApp (EApp (EVar "array") (EVar "JInt")) (EApp (EVar "arrayFromList") (EVar "xs"))) (EApp (EApp (EVar "list") (EVar "JInt")) (EVar "xs")))))
(DProp false "an encoded list of text parses back from its rendered text" ((pp "xs" (TyApp (TyCon "List") (TyCon "String")))) (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "render") (EApp (EApp (EVar "list") (EVar "JString")) (EVar "xs")))) (EApp (EVar "Ok") (EApp (EApp (EVar "list") (EVar "JString")) (EVar "xs")))))
(DTypeSig false "noting" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "noting" ((PVar "seen") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "JInt") (EVar "x")))))
(DTest false "the encoder runs once for each element, from the left" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "encoded") (EApp (EApp (EVar "list") (EApp (EVar "noting") (EVar "seen"))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))) (EApp (EVar "JInt") (ELit (LInt 2))) (EApp (EVar "JInt") (ELit (LInt 3))))) (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))) (ETuple (EVar "encoded") (EUnOp "!" (EVar "seen")))))))
(DTest false "fromMap writes one member for each key, in key order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "jObject") (EListLit))) (EApp (EApp (EVar "fromMap") (EVar "JInt")) (EApp (EVar "Map.fromList") (EListLit)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "b")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "c")) (EApp (EVar "JInt") (ELit (LInt 3))))))) (EApp (EApp (EVar "fromMap") (EVar "JInt")) (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LString "c")) (ELit (LInt 3))) (ETuple (ELit (LString "a")) (ELit (LInt 1))) (ETuple (ELit (LString "b")) (ELit (LInt 2))))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "{\"k\":[1,2]}"))) (EApp (EVar "render") (EApp (EApp (EVar "fromMap") (EApp (EVar "list") (EVar "JInt"))) (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LString "k")) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))))))))))
(DTest false "object keeps the order of its members and leaves out the absent ones" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "jObject") (EListLit))) (EApp (EVar "object") (EListLit))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "b")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1))))))) (EApp (EVar "object") (EListLit (EApp (EApp (EVar "field") (ELit (LString "b"))) (EApp (EVar "JInt") (ELit (LInt 2)))) (EApp (EApp (EVar "field") (ELit (LString "a"))) (EApp (EVar "JInt") (ELit (LInt 1))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "id")) (EApp (EVar "JInt") (ELit (LInt 7)))) (ETuple (ELit (LString "ok")) (EApp (EVar "JBool") (EVar "True")))))) (EApp (EVar "object") (EListLit (EApp (EApp (EVar "field") (ELit (LString "id"))) (EApp (EVar "JInt") (ELit (LInt 7)))) (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "note"))) (EVar "JString")) (EVar "None")) (EApp (EApp (EVar "field") (ELit (LString "ok"))) (EApp (EVar "JBool") (EVar "True")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jObject") (EListLit))) (EApp (EVar "object") (EListLit (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "a"))) (EVar "JInt")) (EVar "None")) (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "b"))) (EVar "JInt")) (EVar "None"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1))))))) (EApp (EVar "object") (EListLit (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "a"))) (EVar "JInt")) (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "b"))) (EVar "JInt")) (EVar "None"))))))))
(DTest false "a null member is written, where an absent one is not" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "{\"result\":null}"))) (EApp (EVar "render") (EApp (EVar "object") (EListLit (EApp (EApp (EVar "field") (ELit (LString "result"))) (EApp (EApp (EVar "nullable") (EVar "JInt")) (EVar "None"))))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "{}"))) (EApp (EVar "render") (EApp (EVar "object") (EListLit (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "result"))) (EVar "JInt")) (EVar "None")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "{\"result\":null}"))) (EApp (EVar "render") (EApp (EVar "object") (EListLit (EApp (EApp (EVar "field") (ELit (LString "result"))) (EVar "JNull")))))))))
(DTest false "a key given twice is written twice" (EApp (EApp (EVar "expectEqual") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 2))))))) (EApp (EVar "object") (EListLit (EApp (EApp (EVar "field") (ELit (LString "a"))) (EApp (EVar "JInt") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "a"))) (EVar "JInt")) (EApp (EVar "Some") (ELit (LInt 2))))))))
(DTest false "members nest" (EApp (EApp (EVar "expectEqual") (ELit (LString "{\"user\":{\"name\":\"Ada\",\"tags\":[\"x\"]},\"n\":1}"))) (EApp (EVar "render") (EApp (EVar "object") (EListLit (EApp (EApp (EVar "field") (ELit (LString "user"))) (EApp (EVar "object") (EListLit (EApp (EApp (EVar "field") (ELit (LString "name"))) (EApp (EVar "JString") (ELit (LString "Ada")))) (EApp (EApp (EVar "field") (ELit (LString "tags"))) (EApp (EApp (EVar "list") (EVar "JString")) (EListLit (ELit (LString "x")))))))) (EApp (EApp (EVar "field") (ELit (LString "n"))) (EApp (EVar "JInt") (ELit (LInt 1)))))))))
(DProp false "object of fields is jObject of the pairs" ((pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EApp (EVar "intToString") (EVar "n")) (EApp (EVar "JInt") (EVar "n"))))) (EVar "ns"))) (DoExpr (EBinOp "==" (EApp (EVar "object") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "key") (PVar "value"))) (EApp (EApp (EVar "field") (EVar "key")) (EVar "value")))) (EVar "pairs"))) (EApp (EVar "jObject") (EVar "pairs"))))))
(DProp false "object writes exactly the members that have a value" ((pp "xs" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "object") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "k"))) (EVar "JInt")) (EVar "x")))) (EVar "xs"))) (EApp (EVar "jObject") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (ELit (LString "k")) (EApp (EVar "JInt") (EVar "n"))))) (EApp (EApp (EVar "filterMap") (ELam ((PVar "x")) (EVar "x"))) (EVar "xs"))))))
(DTest false "the decoder's optionalField and nullable read back what the encoder's write" (EBlock (DoLet false false (PVar "present") (EApp (EVar "object") (EListLit (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "email"))) (EVar "JString")) (EApp (EVar "Some") (ELit (LString "a@b.c")))) (EApp (EApp (EVar "field") (ELit (LString "age"))) (EApp (EApp (EVar "nullable") (EVar "JInt")) (EVar "None")))))) (DoLet false false (PVar "absent") (EApp (EVar "object") (EListLit (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "email"))) (EVar "JString")) (EVar "None")) (EApp (EApp (EVar "field") (ELit (LString "age"))) (EApp (EApp (EVar "nullable") (EVar "JInt")) (EApp (EVar "Some") (ELit (LInt 9)))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "a@b.c"))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.optionalField") (ELit (LString "email"))) (EVar "D.string"))) (EVar "present"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.optionalField") (ELit (LString "email"))) (EVar "D.string"))) (EVar "absent"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.field") (ELit (LString "age"))) (EApp (EVar "D.nullable") (EVar "D.int")))) (EVar "present"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LInt 9))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.field") (ELit (LString "age"))) (EApp (EVar "D.nullable") (EVar "D.int")))) (EVar "absent"))))))))
# MARK
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "parse" false) (mem "render" false))))
(DUse false (UseAlias ("json" "decoder") "D"))
(DUse false (UseGroup ("json" "encoder") ((mem "array" false) (mem "field" false) (mem "fromMap" false) (mem "list" false) (mem "nullable" false) (mem "object" false) (mem "optionalField" false))))
(DUse false (UseGroup ("list") ((mem "filterMap" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTest false "nullable writes null for None and the encoded value for Some" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "JNull")) (EApp (EApp (EVar "nullable") (EVar "JString")) (EVar "None"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "JString") (ELit (LString "x")))) (EApp (EApp (EVar "nullable") (EVar "JString")) (EApp (EVar "Some") (ELit (LString "x"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1)))))) (EApp (EApp (EVar "nullable") (EApp (EVar "list") (EVar "JInt"))) (EApp (EVar "Some") (EListLit (ELit (LInt 1)))))))))
(DTest false "list and array encode each element in order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "jArray") (EListLit))) (EApp (EApp (EVar "list") (EVar "JInt")) (EListLit))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))) (EApp (EVar "JInt") (ELit (LInt 2))) (EApp (EVar "JInt") (ELit (LInt 3)))))) (EApp (EApp (EVar "list") (EVar "JInt")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jArray") (EListLit (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))))) (EApp (EVar "jArray") (EListLit))))) (EApp (EApp (EVar "list") (EApp (EVar "list") (EVar "JInt"))) (EListLit (EListLit (ELit (LInt 1))) (EListLit)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jArray") (EListLit))) (EApp (EApp (EVar "array") (EVar "JBool")) (EApp (EVar "arrayFromList") (EListLit)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jArray") (EListLit (EApp (EVar "JBool") (EVar "True")) (EApp (EVar "JBool") (EVar "False"))))) (EApp (EApp (EVar "array") (EVar "JBool")) (EApp (EVar "arrayFromList") (EListLit (EVar "True") (EVar "False"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "[1.5,null]"))) (EApp (EVar "render") (EApp (EApp (EVar "list") (EApp (EVar "nullable") (EVar "JFloat"))) (EListLit (EApp (EVar "Some") (ELit (LFloat 1.5))) (EVar "None"))))))))
(DProp false "list is jArray of the mapped elements" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "list") (EVar "JInt")) (EVar "xs")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JInt")) (EVar "xs")))) (EBinOp "==" (EApp (EApp (EVar "array") (EVar "JInt")) (EApp (EVar "arrayFromList") (EVar "xs"))) (EApp (EApp (EVar "list") (EVar "JInt")) (EVar "xs")))))
(DProp false "an encoded list of text parses back from its rendered text" ((pp "xs" (TyApp (TyCon "List") (TyCon "String")))) (EBinOp "==" (EApp (EVar "parse") (EApp (EVar "render") (EApp (EApp (EVar "list") (EVar "JString")) (EVar "xs")))) (EApp (EVar "Ok") (EApp (EApp (EVar "list") (EVar "JString")) (EVar "xs")))))
(DTypeSig false "noting" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyCon "Json"))))
(DFunDef false "noting" ((PVar "seen") (PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "JInt") (EVar "x")))))
(DTest false "the encoder runs once for each element, from the left" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "encoded") (EApp (EApp (EVar "list") (EApp (EVar "noting") (EVar "seen"))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))) (EApp (EVar "JInt") (ELit (LInt 2))) (EApp (EVar "JInt") (ELit (LInt 3))))) (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))) (ETuple (EVar "encoded") (EUnOp "!" (EVar "seen")))))))
(DTest false "fromMap writes one member for each key, in key order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "jObject") (EListLit))) (EApp (EApp (EVar "fromMap") (EVar "JInt")) (EApp (EVar "Map.fromList") (EListLit)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "b")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "c")) (EApp (EVar "JInt") (ELit (LInt 3))))))) (EApp (EApp (EVar "fromMap") (EVar "JInt")) (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LString "c")) (ELit (LInt 3))) (ETuple (ELit (LString "a")) (ELit (LInt 1))) (ETuple (ELit (LString "b")) (ELit (LInt 2))))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "{\"k\":[1,2]}"))) (EApp (EVar "render") (EApp (EApp (EVar "fromMap") (EApp (EVar "list") (EVar "JInt"))) (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LString "k")) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))))))))))
(DTest false "object keeps the order of its members and leaves out the absent ones" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "jObject") (EListLit))) (EApp (EVar "object") (EListLit))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "b")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1))))))) (EApp (EVar "object") (EListLit (EApp (EApp (EVar "field") (ELit (LString "b"))) (EApp (EVar "JInt") (ELit (LInt 2)))) (EApp (EApp (EVar "field") (ELit (LString "a"))) (EApp (EVar "JInt") (ELit (LInt 1))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "id")) (EApp (EVar "JInt") (ELit (LInt 7)))) (ETuple (ELit (LString "ok")) (EApp (EVar "JBool") (EVar "True")))))) (EApp (EVar "object") (EListLit (EApp (EApp (EVar "field") (ELit (LString "id"))) (EApp (EVar "JInt") (ELit (LInt 7)))) (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "note"))) (EVar "JString")) (EVar "None")) (EApp (EApp (EVar "field") (ELit (LString "ok"))) (EApp (EVar "JBool") (EVar "True")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jObject") (EListLit))) (EApp (EVar "object") (EListLit (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "a"))) (EVar "JInt")) (EVar "None")) (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "b"))) (EVar "JInt")) (EVar "None"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1))))))) (EApp (EVar "object") (EListLit (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "a"))) (EVar "JInt")) (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "b"))) (EVar "JInt")) (EVar "None"))))))))
(DTest false "a null member is written, where an absent one is not" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "{\"result\":null}"))) (EApp (EVar "render") (EApp (EVar "object") (EListLit (EApp (EApp (EVar "field") (ELit (LString "result"))) (EApp (EApp (EVar "nullable") (EVar "JInt")) (EVar "None"))))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "{}"))) (EApp (EVar "render") (EApp (EVar "object") (EListLit (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "result"))) (EVar "JInt")) (EVar "None")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "{\"result\":null}"))) (EApp (EVar "render") (EApp (EVar "object") (EListLit (EApp (EApp (EVar "field") (ELit (LString "result"))) (EVar "JNull")))))))))
(DTest false "a key given twice is written twice" (EApp (EApp (EVar "expectEqual") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))) (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 2))))))) (EApp (EVar "object") (EListLit (EApp (EApp (EVar "field") (ELit (LString "a"))) (EApp (EVar "JInt") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "a"))) (EVar "JInt")) (EApp (EVar "Some") (ELit (LInt 2))))))))
(DTest false "members nest" (EApp (EApp (EVar "expectEqual") (ELit (LString "{\"user\":{\"name\":\"Ada\",\"tags\":[\"x\"]},\"n\":1}"))) (EApp (EVar "render") (EApp (EVar "object") (EListLit (EApp (EApp (EVar "field") (ELit (LString "user"))) (EApp (EVar "object") (EListLit (EApp (EApp (EVar "field") (ELit (LString "name"))) (EApp (EVar "JString") (ELit (LString "Ada")))) (EApp (EApp (EVar "field") (ELit (LString "tags"))) (EApp (EApp (EVar "list") (EVar "JString")) (EListLit (ELit (LString "x")))))))) (EApp (EApp (EVar "field") (ELit (LString "n"))) (EApp (EVar "JInt") (ELit (LInt 1)))))))))
(DProp false "object of fields is jObject of the pairs" ((pp "ns" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EApp (EVar "intToString") (EVar "n")) (EApp (EVar "JInt") (EVar "n"))))) (EVar "ns"))) (DoExpr (EBinOp "==" (EApp (EVar "object") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "key") (PVar "value"))) (EApp (EApp (EVar "field") (EVar "key")) (EVar "value")))) (EVar "pairs"))) (EApp (EVar "jObject") (EVar "pairs"))))))
(DProp false "object writes exactly the members that have a value" ((pp "xs" (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "object") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "k"))) (EVar "JInt")) (EVar "x")))) (EVar "xs"))) (EApp (EVar "jObject") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (ELit (LString "k")) (EApp (EVar "JInt") (EVar "n"))))) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "x")) (EVar "x"))) (EVar "xs"))))))
(DTest false "the decoder's optionalField and nullable read back what the encoder's write" (EBlock (DoLet false false (PVar "present") (EApp (EVar "object") (EListLit (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "email"))) (EVar "JString")) (EApp (EVar "Some") (ELit (LString "a@b.c")))) (EApp (EApp (EVar "field") (ELit (LString "age"))) (EApp (EApp (EVar "nullable") (EVar "JInt")) (EVar "None")))))) (DoLet false false (PVar "absent") (EApp (EVar "object") (EListLit (EApp (EApp (EApp (EVar "optionalField") (ELit (LString "email"))) (EVar "JString")) (EVar "None")) (EApp (EApp (EVar "field") (ELit (LString "age"))) (EApp (EApp (EVar "nullable") (EVar "JInt")) (EApp (EVar "Some") (ELit (LInt 9)))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LString "a@b.c"))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.optionalField") (ELit (LString "email"))) (EVar "D.string"))) (EVar "present"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.optionalField") (ELit (LString "email"))) (EVar "D.string"))) (EVar "absent"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.field") (ELit (LString "age"))) (EApp (EVar "D.nullable") (EVar "D.int")))) (EVar "present"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (ELit (LInt 9))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.field") (ELit (LString "age"))) (EApp (EVar "D.nullable") (EVar "D.int")))) (EVar "absent"))))))))
