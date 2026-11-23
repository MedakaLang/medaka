# META
source_lines=123
stages=DESUGAR,MARK
# SOURCE
import json.{Json(..), jArray, jObject, parse}
import json_decode as D
import json_decode.{DecodeError(..), DecodeProblem(..), PathSegment(..)}
import test.{expectAll, expectEqual, expectOkThen}

data User = User String Int deriving (Eq, Debug)

user : D.Decoder User
user = deferAp (deferMap User (D.field "name" D.string)) (D.field "age" D.int)

test "decode a record from a real parsed JSON document" =
  expectOkThen
    (j => expectEqual (Ok (User "Ada" 37)) (D.decode user j))
    (parse "{\"name\":\"Ada\",\"age\":37}")

test "a nested array error carries a structured path" =
  expectEqual
    (Err
      (DecodeError
        [Field "items", Index 1, Field "name"]
        (Expected "string" "integer")))
    (D.decode
      (D.field "items" (D.list (D.field "name" D.string)))
      (jObject [
        (
          "items",
          jArray [jObject [("name", JString "one")], jObject [("name", JInt 2)]],
        ),
      ]))

test "missing, null, and a malformed optional field stay distinct" = expectAll [
  expectEqual
    (Ok None)
    (D.decode (D.optionalField "name" D.string) (jObject [])),
  expectEqual
    (Err (DecodeError [Field "name"] (Expected "string" "null")))
    (D.decode (D.optionalField "name" D.string) (jObject [("name", JNull)])),
  expectEqual
    (Err (DecodeError [Field "name"] (Expected "string" "integer")))
    (D.decode (D.optionalField "name" D.string) (jObject [("name", JInt 1)])),
  expectEqual
    (Err (DecodeError [Field "name"] (MissingField "name")))
    (D.decode (D.field "name" D.string) (jObject [])),
  expectEqual
    (Ok (Some None))
    (D.decode
      (D.optionalField "name" (D.nullable D.string))
      (jObject [("name", JNull)])),
  expectEqual
    (Ok (Some (Some "ok")))
    (D.decode
      (D.optionalField "name" (D.nullable D.string))
      (jObject [("name", JString "ok")])),
]

test "array bounds and root types are reported" = expectAll [
  expectEqual
    (Err (DecodeError [Index (-1)] (MissingIndex (-1))))
    (D.decode (D.index (-1) D.int) (jArray [JInt 1])),
  expectEqual
    (Err (DecodeError [Index 1] (MissingIndex 1)))
    (D.decode (D.index 1 D.int) (jArray [JInt 1])),
  expectEqual
    (Err (DecodeError [] (Expected "object" "null")))
    (D.decode (D.optionalField "x" D.int) JNull),
]

test "alternatives try each decoder and retain the first error" = expectAll [
  expectEqual
    (Ok 7)
    (D.decode
      (D.oneOf [D.field "a" D.int, D.field "b" D.int])
      (jObject [("b", JInt 7)])),
  expectEqual
    (Err (DecodeError [Field "a"] (MissingField "a")))
    (D.decode (D.oneOf [D.field "a" D.int, D.field "b" D.int]) (jObject [])),
  expectEqual
    (Err (DecodeError [] NoAlternatives))
    (D.decode (D.oneOf ([] : List (D.Decoder Int))) JNull),
]

test "number accepts ints and floats while float accepts floats" = expectAll [
  expectEqual (Ok 2.0) (D.decode D.number (JInt 2)),
  expectEqual (Ok 2.5) (D.decode D.number (JFloat 2.5)),
  expectEqual
    (Err (DecodeError [] (Expected "float" "integer")))
    (D.decode D.float (JInt 2)),
]

test "deferThen chooses a decoder on the same input" =
  expectEqual
    (Ok 5)
    (D.decode
      (deferThen (D.field "which" D.string) (name => D.field name D.int))
      (jObject [("which", JString "age"), ("age", JInt 5)]))

test "error messages render escaped field names and indexes" =
  expectEqual
    "$[\"a.b\"][2]: expected string, found null"
    (D.errorMessage
      (DecodeError [Field "a.b", Index 2] (Expected "string" "null")))

test "custom validation errors inherit the field path" =
  expectEqual
    (Err (DecodeError [Field "age"] (CustomFailure "must be positive")))
    (D.decode
      (D.field
        "age"
        (deferThen D.int (n =>
          if n > 0 then deferPure n else D.failWith "must be positive")))
      (jObject [("age", JInt 0)]))

clockInt : D.DecoderE <Clock> Int
clockInt = D.DecoderE (j =>
  let _ = monotonicSec ()
  D.decode D.int j)

test "nested decoders carry the effects of their steps" =
  expectEqual
    (Ok [1, 2])
    (D.decode
      (D.field "items" (D.list clockInt))
      (jObject [("items", jArray [JInt 1, JInt 2])]))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "parse" false))))
(DUse false (UseAlias ("json_decode") "D"))
(DUse false (UseGroup ("json_decode") ((mem "DecodeError" true) (mem "DecodeProblem" true) (mem "PathSegment" true))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectOkThen" false))))
(DData Private "User" () ((variant "User" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "User")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "User" (PVar "__a0") (PVar "__a1")) (PCon "User" (PVar "__b0") (PVar "__b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))))))))
(DImpl true "Debug" ((TyCon "User")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "User" (PVar "__a0") (PVar "__a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "User ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a1")))))))))
(DTypeSig false "user" (TyApp (TyCon "D.Decoder") (TyCon "User")))
(DFunDef false "user" () (EApp (EApp (EVar "deferAp") (EApp (EApp (EVar "deferMap") (EVar "User")) (EApp (EApp (EVar "D.field") (ELit (LString "name"))) (EVar "D.string")))) (EApp (EApp (EVar "D.field") (ELit (LString "age"))) (EVar "D.int"))))
(DTest false "decode a record from a real parsed JSON document" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "j")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "User") (ELit (LString "Ada"))) (ELit (LInt 37))))) (EApp (EApp (EVar "D.decode") (EVar "user")) (EVar "j"))))) (EApp (EVar "parse") (ELit (LString "{\"name\":\"Ada\",\"age\":37}")))))
(DTest false "a nested array error carries a structured path" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (ELit (LString "items"))) (EApp (EVar "Index") (ELit (LInt 1))) (EApp (EVar "Field") (ELit (LString "name"))))) (EApp (EApp (EVar "Expected") (ELit (LString "string"))) (ELit (LString "integer")))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.field") (ELit (LString "items"))) (EApp (EVar "D.list") (EApp (EApp (EVar "D.field") (ELit (LString "name"))) (EVar "D.string"))))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "items")) (EApp (EVar "jArray") (EListLit (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (ELit (LString "one")))))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JInt") (ELit (LInt 2))))))))))))))
(DTest false "missing, null, and a malformed optional field stay distinct" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.optionalField") (ELit (LString "name"))) (EVar "D.string"))) (EApp (EVar "jObject") (EListLit)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (ELit (LString "name"))))) (EApp (EApp (EVar "Expected") (ELit (LString "string"))) (ELit (LString "null")))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.optionalField") (ELit (LString "name"))) (EVar "D.string"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EVar "JNull")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (ELit (LString "name"))))) (EApp (EApp (EVar "Expected") (ELit (LString "string"))) (ELit (LString "integer")))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.optionalField") (ELit (LString "name"))) (EVar "D.string"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JInt") (ELit (LInt 1)))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (ELit (LString "name"))))) (EApp (EVar "MissingField") (ELit (LString "name")))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.field") (ELit (LString "name"))) (EVar "D.string"))) (EApp (EVar "jObject") (EListLit)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "None")))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.optionalField") (ELit (LString "name"))) (EApp (EVar "D.nullable") (EVar "D.string")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EVar "JNull")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LString "ok")))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.optionalField") (ELit (LString "name"))) (EApp (EVar "D.nullable") (EVar "D.string")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (ELit (LString "ok")))))))))))
(DTest false "array bounds and root types are reported" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Index") (EUnOp "-" (ELit (LInt 1)))))) (EApp (EVar "MissingIndex") (EUnOp "-" (ELit (LInt 1))))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.index") (EUnOp "-" (ELit (LInt 1)))) (EVar "D.int"))) (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Index") (ELit (LInt 1))))) (EApp (EVar "MissingIndex") (ELit (LInt 1)))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.index") (ELit (LInt 1))) (EVar "D.int"))) (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EApp (EApp (EVar "Expected") (ELit (LString "object"))) (ELit (LString "null")))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.optionalField") (ELit (LString "x"))) (EVar "D.int"))) (EVar "JNull"))))))
(DTest false "alternatives try each decoder and retain the first error" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 7)))) (EApp (EApp (EVar "D.decode") (EApp (EVar "D.oneOf") (EListLit (EApp (EApp (EVar "D.field") (ELit (LString "a"))) (EVar "D.int")) (EApp (EApp (EVar "D.field") (ELit (LString "b"))) (EVar "D.int"))))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "b")) (EApp (EVar "JInt") (ELit (LInt 7)))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (ELit (LString "a"))))) (EApp (EVar "MissingField") (ELit (LString "a")))))) (EApp (EApp (EVar "D.decode") (EApp (EVar "D.oneOf") (EListLit (EApp (EApp (EVar "D.field") (ELit (LString "a"))) (EVar "D.int")) (EApp (EApp (EVar "D.field") (ELit (LString "b"))) (EVar "D.int"))))) (EApp (EVar "jObject") (EListLit)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EVar "NoAlternatives")))) (EApp (EApp (EVar "D.decode") (EApp (EVar "D.oneOf") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "D.Decoder") (TyCon "Int")))))) (EVar "JNull"))))))
(DTest false "number accepts ints and floats while float accepts floats" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LFloat 2.0)))) (EApp (EApp (EVar "D.decode") (EVar "D.number")) (EApp (EVar "JInt") (ELit (LInt 2))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LFloat 2.5)))) (EApp (EApp (EVar "D.decode") (EVar "D.number")) (EApp (EVar "JFloat") (ELit (LFloat 2.5))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EApp (EApp (EVar "Expected") (ELit (LString "float"))) (ELit (LString "integer")))))) (EApp (EApp (EVar "D.decode") (EVar "D.float")) (EApp (EVar "JInt") (ELit (LInt 2))))))))
(DTest false "deferThen chooses a decoder on the same input" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 5)))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "deferThen") (EApp (EApp (EVar "D.field") (ELit (LString "which"))) (EVar "D.string"))) (ELam ((PVar "name")) (EApp (EApp (EVar "D.field") (EVar "name")) (EVar "D.int"))))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "which")) (EApp (EVar "JString") (ELit (LString "age")))) (ETuple (ELit (LString "age")) (EApp (EVar "JInt") (ELit (LInt 5)))))))))
(DTest false "error messages render escaped field names and indexes" (EApp (EApp (EVar "expectEqual") (ELit (LString "$[\"a.b\"][2]: expected string, found null"))) (EApp (EVar "D.errorMessage") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (ELit (LString "a.b"))) (EApp (EVar "Index") (ELit (LInt 2))))) (EApp (EApp (EVar "Expected") (ELit (LString "string"))) (ELit (LString "null")))))))
(DTest false "custom validation errors inherit the field path" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (ELit (LString "age"))))) (EApp (EVar "CustomFailure") (ELit (LString "must be positive")))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.field") (ELit (LString "age"))) (EApp (EApp (EVar "deferThen") (EVar "D.int")) (ELam ((PVar "n")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EApp (EVar "deferPure") (EVar "n")) (EApp (EVar "D.failWith") (ELit (LString "must be positive")))))))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "age")) (EApp (EVar "JInt") (ELit (LInt 0)))))))))
(DTypeSig false "clockInt" (TyApp (TyApp (TyCon "D.DecoderE") (TyRow ("Clock") None)) (TyCon "Int")))
(DFunDef false "clockInt" () (EApp (EVar "D.DecoderE") (ELam ((PVar "j")) (EBlock (DoLet false false PWild (EApp (EVar "monotonicSec") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "D.decode") (EVar "D.int")) (EVar "j")))))))
(DTest false "nested decoders carry the effects of their steps" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.field") (ELit (LString "items"))) (EApp (EVar "D.list") (EVar "clockInt")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "items")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))) (EApp (EVar "JInt") (ELit (LInt 2)))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "parse" false))))
(DUse false (UseAlias ("json_decode") "D"))
(DUse false (UseGroup ("json_decode") ((mem "DecodeError" true) (mem "DecodeProblem" true) (mem "PathSegment" true))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectOkThen" false))))
(DData Private "User" () ((variant "User" (ConPos (TyCon "String") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "User")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "User" (PVar "__a0") (PVar "__a1")) (PCon "User" (PVar "__b0") (PVar "__b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))))))))
(DImpl true "Debug" ((TyCon "User")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "User" (PVar "__a0") (PVar "__a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "User ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a1")))))))))
(DTypeSig false "user" (TyApp (TyCon "D.Decoder") (TyCon "User")))
(DFunDef false "user" () (EApp (EApp (EMethodRef "deferAp") (EApp (EApp (EMethodRef "deferMap") (EVar "User")) (EApp (EApp (EVar "D.field") (ELit (LString "name"))) (EVar "D.string")))) (EApp (EApp (EVar "D.field") (ELit (LString "age"))) (EVar "D.int"))))
(DTest false "decode a record from a real parsed JSON document" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "j")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EApp (EVar "User") (ELit (LString "Ada"))) (ELit (LInt 37))))) (EApp (EApp (EVar "D.decode") (EVar "user")) (EVar "j"))))) (EApp (EVar "parse") (ELit (LString "{\"name\":\"Ada\",\"age\":37}")))))
(DTest false "a nested array error carries a structured path" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (ELit (LString "items"))) (EApp (EVar "Index") (ELit (LInt 1))) (EApp (EVar "Field") (ELit (LString "name"))))) (EApp (EApp (EVar "Expected") (ELit (LString "string"))) (ELit (LString "integer")))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.field") (ELit (LString "items"))) (EApp (EVar "D.list") (EApp (EApp (EVar "D.field") (ELit (LString "name"))) (EVar "D.string"))))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "items")) (EApp (EVar "jArray") (EListLit (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (ELit (LString "one")))))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JInt") (ELit (LInt 2))))))))))))))
(DTest false "missing, null, and a malformed optional field stay distinct" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "None"))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.optionalField") (ELit (LString "name"))) (EVar "D.string"))) (EApp (EVar "jObject") (EListLit)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (ELit (LString "name"))))) (EApp (EApp (EVar "Expected") (ELit (LString "string"))) (ELit (LString "null")))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.optionalField") (ELit (LString "name"))) (EVar "D.string"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EVar "JNull")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (ELit (LString "name"))))) (EApp (EApp (EVar "Expected") (ELit (LString "string"))) (ELit (LString "integer")))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.optionalField") (ELit (LString "name"))) (EVar "D.string"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JInt") (ELit (LInt 1)))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (ELit (LString "name"))))) (EApp (EVar "MissingField") (ELit (LString "name")))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.field") (ELit (LString "name"))) (EVar "D.string"))) (EApp (EVar "jObject") (EListLit)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EVar "None")))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.optionalField") (ELit (LString "name"))) (EApp (EVar "D.nullable") (EVar "D.string")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EVar "JNull")))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EApp (EVar "Some") (ELit (LString "ok")))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.optionalField") (ELit (LString "name"))) (EApp (EVar "D.nullable") (EVar "D.string")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (ELit (LString "ok")))))))))))
(DTest false "array bounds and root types are reported" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Index") (EUnOp "-" (ELit (LInt 1)))))) (EApp (EVar "MissingIndex") (EUnOp "-" (ELit (LInt 1))))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.index") (EUnOp "-" (ELit (LInt 1)))) (EVar "D.int"))) (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Index") (ELit (LInt 1))))) (EApp (EVar "MissingIndex") (ELit (LInt 1)))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.index") (ELit (LInt 1))) (EVar "D.int"))) (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EApp (EApp (EVar "Expected") (ELit (LString "object"))) (ELit (LString "null")))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.optionalField") (ELit (LString "x"))) (EVar "D.int"))) (EVar "JNull"))))))
(DTest false "alternatives try each decoder and retain the first error" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 7)))) (EApp (EApp (EVar "D.decode") (EApp (EVar "D.oneOf") (EListLit (EApp (EApp (EVar "D.field") (ELit (LString "a"))) (EVar "D.int")) (EApp (EApp (EVar "D.field") (ELit (LString "b"))) (EVar "D.int"))))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "b")) (EApp (EVar "JInt") (ELit (LInt 7)))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (ELit (LString "a"))))) (EApp (EVar "MissingField") (ELit (LString "a")))))) (EApp (EApp (EVar "D.decode") (EApp (EVar "D.oneOf") (EListLit (EApp (EApp (EVar "D.field") (ELit (LString "a"))) (EVar "D.int")) (EApp (EApp (EVar "D.field") (ELit (LString "b"))) (EVar "D.int"))))) (EApp (EVar "jObject") (EListLit)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EVar "NoAlternatives")))) (EApp (EApp (EVar "D.decode") (EApp (EVar "D.oneOf") (EAnnot (EListLit) (TyApp (TyCon "List") (TyApp (TyCon "D.Decoder") (TyCon "Int")))))) (EVar "JNull"))))))
(DTest false "number accepts ints and floats while float accepts floats" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LFloat 2.0)))) (EApp (EApp (EVar "D.decode") (EVar "D.number")) (EApp (EVar "JInt") (ELit (LInt 2))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LFloat 2.5)))) (EApp (EApp (EVar "D.decode") (EVar "D.number")) (EApp (EVar "JFloat") (ELit (LFloat 2.5))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EApp (EApp (EVar "Expected") (ELit (LString "float"))) (ELit (LString "integer")))))) (EApp (EApp (EVar "D.decode") (EVar "D.float")) (EApp (EVar "JInt") (ELit (LInt 2))))))))
(DTest false "deferThen chooses a decoder on the same input" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ELit (LInt 5)))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EMethodRef "deferThen") (EApp (EApp (EVar "D.field") (ELit (LString "which"))) (EVar "D.string"))) (ELam ((PVar "name")) (EApp (EApp (EVar "D.field") (EVar "name")) (EVar "D.int"))))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "which")) (EApp (EVar "JString") (ELit (LString "age")))) (ETuple (ELit (LString "age")) (EApp (EVar "JInt") (ELit (LInt 5)))))))))
(DTest false "error messages render escaped field names and indexes" (EApp (EApp (EVar "expectEqual") (ELit (LString "$[\"a.b\"][2]: expected string, found null"))) (EApp (EVar "D.errorMessage") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (ELit (LString "a.b"))) (EApp (EVar "Index") (ELit (LInt 2))))) (EApp (EApp (EVar "Expected") (ELit (LString "string"))) (ELit (LString "null")))))))
(DTest false "custom validation errors inherit the field path" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (ELit (LString "age"))))) (EApp (EVar "CustomFailure") (ELit (LString "must be positive")))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.field") (ELit (LString "age"))) (EApp (EApp (EMethodRef "deferThen") (EVar "D.int")) (ELam ((PVar "n")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EApp (EMethodRef "deferPure") (EVar "n")) (EApp (EVar "D.failWith") (ELit (LString "must be positive")))))))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "age")) (EApp (EVar "JInt") (ELit (LInt 0)))))))))
(DTypeSig false "clockInt" (TyApp (TyApp (TyCon "D.DecoderE") (TyRow ("Clock") None)) (TyCon "Int")))
(DFunDef false "clockInt" () (EApp (EVar "D.DecoderE") (ELam ((PVar "j")) (EBlock (DoLet false false PWild (EApp (EVar "monotonicSec") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "D.decode") (EVar "D.int")) (EVar "j")))))))
(DTest false "nested decoders carry the effects of their steps" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EApp (EVar "D.decode") (EApp (EApp (EVar "D.field") (ELit (LString "items"))) (EApp (EVar "D.list") (EVar "clockInt")))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "items")) (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (ELit (LInt 1))) (EApp (EVar "JInt") (ELit (LInt 2)))))))))))
