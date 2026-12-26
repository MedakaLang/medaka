# META
source_lines=197
stages=DESUGAR,MARK
# SOURCE
import json.{Json(..), jArray, jObject, parse}
import json.decoder as D
import json.decoder.{DecodeError(..), DecodeProblem(..), PathSegment(..)}
import list.{drop, head, last, take}
import test.{expectAll, expectEqual, expectOkThen}

data User = User { name : String, age : Int } deriving (Eq, Debug)

user : D.Decoder User
user =
  deferAp
    (deferMap
      (name age => User { name = name, age = age })
      (D.field "name" D.string))
    (D.field "age" D.int)

test "decode a record from a real parsed JSON document" =
  expectOkThen
    (j => expectEqual (Ok User { name = "Ada", age = 37 }) (D.decode user j))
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

chunkSummary : List Int -> (Int, Option Int)
chunkSummary values = go values 0 None
  where
    go [] count final = (count, final)
    go remaining count _ =
      let chunk = take 64 remaining
      go (drop 64 remaining) (count + length chunk) (last chunk)

test "large arrays decode without exhausting the evaluator stack" =
  let input = JArray (arrayMakeWith 50000 (i => JInt i))
  expectOkThen
    (values => expectAll [
      expectEqual (Some 0) (head values),
      expectEqual (50000, Some 49999) (chunkSummary values),
    ])
    (mapErr D.errorMessage (D.decode (D.list D.int) input))

checkedElement : Ref Int -> Json -> Result DecodeError Int
checkedElement seen j =
  let expected = !seen
  seen := expected + 1
  match j
    JInt n =>
      if n /= expected then
        Err (DecodeError [] (CustomFailure "out of order"))
      else if n == 32769 then
        Err (DecodeError [] (CustomFailure "stop"))
      else
        Ok n
    _ => Err (DecodeError [] (CustomFailure "expected integer"))

test "array decoding evaluates left to right and stops at the first failure" =
  let seen = Ref 0
  let input = JArray (arrayMakeWith 50000 (i => JInt i))
  let actual = D.decode (D.list (D.DecoderE (j => checkedElement seen j))) input
  expectAll [
    expectEqual (Err (DecodeError [Index 32769] (CustomFailure "stop"))) actual,
    expectEqual 32770 !seen,
  ]

test "a decode error displays as its message" =
  expectEqual
    "$[\"age\"]: expected integer, found string"
    (display (DecodeError [Field "age"] (Expected "integer" "string")))

test "members decodes an object's pairs in stored order, with the key in an error's path" = expectAll
  [
    expectEqual
      (Ok [("b", 2), ("a", 1)])
      (D.decode (D.members D.int) (jObject [("b", JInt 2), ("a", JInt 1)])),
    expectEqual (Ok []) (D.decode (D.members D.int) (jObject [])),
    expectEqual
      (Err (DecodeError [Field "a"] (Expected "integer" "string")))
      (D.decode
        (D.members D.int)
        (jObject [("b", JInt 2), ("a", JString "x")])),
    expectEqual
      (Err (DecodeError [] (Expected "object" "array")))
      (D.decode (D.members D.int) (jArray [])),
  ]

test "a large object decodes without exhausting the evaluator stack" =
  let input = JObject (arrayMakeWith 50000 (i => (intToString i, JInt i)))
  expectOkThen
    (pairs =>
      expectEqual (50000, Some ("49999", 49999)) (length pairs, last pairs))
    (mapErr D.errorMessage (D.decode (D.members D.int) input))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "parse" false))))
(DUse false (UseAlias ("json" "decoder") "D"))
(DUse false (UseGroup ("json" "decoder") ((mem "DecodeError" true) (mem "DecodeProblem" true) (mem "PathSegment" true))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "head" false) (mem "last" false) (mem "take" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectOkThen" false))))
(DData Private "User" () ((variant "User" (ConNamed (field "name" (TyCon "String")) (field "age" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "User")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "User" ((rf "name" (PVar "$der$a0")) (rf "age" (PVar "$der$a1"))) false) (PRec "User" ((rf "name" (PVar "$der$b0")) (rf "age" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "User")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "User" ((rf "name" (PVar "$der$a0")) (rf "age" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "User {")) (ELit (LString " name = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", age = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig false "user" (TyApp (TyCon "D.Decoder") (TyCon "User")))
(DFunDef false "user" () (EApp (EApp (EVar "deferAp") (EApp (EApp (EVar "deferMap") (ELam ((PVar "name") (PVar "age")) (ERecordCreate "User" ((fa "name" (EVar "name")) (fa "age" (EVar "age")))))) (EApp (EApp (EVar "D.field") (ELit (LString "name"))) (EVar "D.string")))) (EApp (EApp (EVar "D.field") (ELit (LString "age"))) (EVar "D.int"))))
(DTest false "decode a record from a real parsed JSON document" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "j")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ERecordCreate "User" ((fa "name" (ELit (LString "Ada"))) (fa "age" (ELit (LInt 37))))))) (EApp (EApp (EVar "D.decode") (EVar "user")) (EVar "j"))))) (EApp (EVar "parse") (ELit (LString "{\"name\":\"Ada\",\"age\":37}")))))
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
(DTypeSig false "chunkSummary" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "chunkSummary" ((PVar "values")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "count") (PVar "final")) (ETuple (EVar "count") (EVar "final"))) (clause ((PVar "remaining") (PVar "count") PWild) (EBlock (DoLet false false (PVar "chunk") (EApp (EApp (EVar "take") (ELit (LInt 64))) (EVar "remaining"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "drop") (ELit (LInt 64))) (EVar "remaining"))) (EBinOp "+" (EVar "count") (EApp (EVar "length") (EVar "chunk")))) (EApp (EVar "last") (EVar "chunk")))))))) (EApp (EApp (EApp (EVar "go") (EVar "values")) (ELit (LInt 0))) (EVar "None"))))
(DTest false "large arrays decode without exhausting the evaluator stack" (EBlock (DoLet false false (PVar "input") (EApp (EVar "JArray") (EApp (EApp (EVar "arrayMakeWith") (ELit (LInt 50000))) (ELam ((PVar "i")) (EApp (EVar "JInt") (EVar "i")))))) (DoExpr (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "values")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EVar "head") (EVar "values"))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 50000)) (EApp (EVar "Some") (ELit (LInt 49999))))) (EApp (EVar "chunkSummary") (EVar "values"))))))) (EApp (EApp (EVar "mapErr") (EVar "D.errorMessage")) (EApp (EApp (EVar "D.decode") (EApp (EVar "D.list") (EVar "D.int"))) (EVar "input")))))))
(DTypeSig false "checkedElement" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyCon "Int")))))
(DFunDef false "checkedElement" ((PVar "seen") (PVar "j")) (EBlock (DoLet false false (PVar "expected") (EUnOp "!" (EVar "seen"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "+" (EVar "expected") (ELit (LInt 1))))) (DoExpr (EMatch (EVar "j") (arm (PCon "JInt" (PVar "n")) () (EIf (EBinOp "/=" (EVar "n") (EVar "expected")) (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EApp (EVar "CustomFailure") (ELit (LString "out of order"))))) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 32769))) (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EApp (EVar "CustomFailure") (ELit (LString "stop"))))) (EApp (EVar "Ok") (EVar "n"))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EApp (EVar "CustomFailure") (ELit (LString "expected integer"))))))))))
(DTest false "array decoding evaluates left to right and stops at the first failure" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "input") (EApp (EVar "JArray") (EApp (EApp (EVar "arrayMakeWith") (ELit (LInt 50000))) (ELam ((PVar "i")) (EApp (EVar "JInt") (EVar "i")))))) (DoLet false false (PVar "actual") (EApp (EApp (EVar "D.decode") (EApp (EVar "D.list") (EApp (EVar "D.DecoderE") (ELam ((PVar "j")) (EApp (EApp (EVar "checkedElement") (EVar "seen")) (EVar "j")))))) (EVar "input"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Index") (ELit (LInt 32769))))) (EApp (EVar "CustomFailure") (ELit (LString "stop")))))) (EVar "actual")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 32770))) (EUnOp "!" (EVar "seen"))))))))
(DTest false "a decode error displays as its message" (EApp (EApp (EVar "expectEqual") (ELit (LString "$[\"age\"]: expected integer, found string"))) (EApp (EVar "display") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (ELit (LString "age"))))) (EApp (EApp (EVar "Expected") (ELit (LString "integer"))) (ELit (LString "string")))))))
(DTest false "members decodes an object's pairs in stored order, with the key in an error's path" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 2))) (ETuple (ELit (LString "a")) (ELit (LInt 1)))))) (EApp (EApp (EVar "D.decode") (EApp (EVar "D.members") (EVar "D.int"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "b")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EApp (EVar "D.decode") (EApp (EVar "D.members") (EVar "D.int"))) (EApp (EVar "jObject") (EListLit)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (ELit (LString "a"))))) (EApp (EApp (EVar "Expected") (ELit (LString "integer"))) (ELit (LString "string")))))) (EApp (EApp (EVar "D.decode") (EApp (EVar "D.members") (EVar "D.int"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "b")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "a")) (EApp (EVar "JString") (ELit (LString "x")))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EApp (EApp (EVar "Expected") (ELit (LString "object"))) (ELit (LString "array")))))) (EApp (EApp (EVar "D.decode") (EApp (EVar "D.members") (EVar "D.int"))) (EApp (EVar "jArray") (EListLit)))))))
(DTest false "a large object decodes without exhausting the evaluator stack" (EBlock (DoLet false false (PVar "input") (EApp (EVar "JObject") (EApp (EApp (EVar "arrayMakeWith") (ELit (LInt 50000))) (ELam ((PVar "i")) (ETuple (EApp (EVar "intToString") (EVar "i")) (EApp (EVar "JInt") (EVar "i"))))))) (DoExpr (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "pairs")) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 50000)) (EApp (EVar "Some") (ETuple (ELit (LString "49999")) (ELit (LInt 49999)))))) (ETuple (EApp (EVar "length") (EVar "pairs")) (EApp (EVar "last") (EVar "pairs")))))) (EApp (EApp (EVar "mapErr") (EVar "D.errorMessage")) (EApp (EApp (EVar "D.decode") (EApp (EVar "D.members") (EVar "D.int"))) (EVar "input")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false) (mem "parse" false))))
(DUse false (UseAlias ("json" "decoder") "D"))
(DUse false (UseGroup ("json" "decoder") ((mem "DecodeError" true) (mem "DecodeProblem" true) (mem "PathSegment" true))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "head" false) (mem "last" false) (mem "take" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectOkThen" false))))
(DData Private "User" () ((variant "User" (ConNamed (field "name" (TyCon "String")) (field "age" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "User")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "User" ((rf "name" (PVar "$der$a0")) (rf "age" (PVar "$der$a1"))) false) (PRec "User" ((rf "name" (PVar "$der$b0")) (rf "age" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "User")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "User" ((rf "name" (PVar "$der$a0")) (rf "age" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "User {")) (ELit (LString " name = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", age = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig false "user" (TyApp (TyCon "D.Decoder") (TyCon "User")))
(DFunDef false "user" () (EApp (EApp (EMethodRef "deferAp") (EApp (EApp (EMethodRef "deferMap") (ELam ((PVar "name") (PVar "age")) (ERecordCreate "User" ((fa "name" (EVar "name")) (fa "age" (EVar "age")))))) (EApp (EApp (EVar "D.field") (ELit (LString "name"))) (EVar "D.string")))) (EApp (EApp (EVar "D.field") (ELit (LString "age"))) (EVar "D.int"))))
(DTest false "decode a record from a real parsed JSON document" (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "j")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (ERecordCreate "User" ((fa "name" (ELit (LString "Ada"))) (fa "age" (ELit (LInt 37))))))) (EApp (EApp (EVar "D.decode") (EVar "user")) (EVar "j"))))) (EApp (EVar "parse") (ELit (LString "{\"name\":\"Ada\",\"age\":37}")))))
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
(DTypeSig false "chunkSummary" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "chunkSummary" ((PVar "values")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "count") (PVar "final")) (ETuple (EDictApp "count") (EVar "final"))) (clause ((PVar "remaining") (PVar "count") PWild) (EBlock (DoLet false false (PVar "chunk") (EApp (EApp (EVar "take") (ELit (LInt 64))) (EVar "remaining"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "drop") (ELit (LInt 64))) (EVar "remaining"))) (EBinOp "+" (EDictApp "count") (EApp (EMethodRef "length") (EVar "chunk")))) (EApp (EVar "last") (EVar "chunk")))))))) (EApp (EApp (EApp (EVar "go") (EVar "values")) (ELit (LInt 0))) (EVar "None"))))
(DTest false "large arrays decode without exhausting the evaluator stack" (EBlock (DoLet false false (PVar "input") (EApp (EVar "JArray") (EApp (EApp (EVar "arrayMakeWith") (ELit (LInt 50000))) (ELam ((PVar "i")) (EApp (EVar "JInt") (EVar "i")))))) (DoExpr (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "values")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EVar "head") (EVar "values"))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 50000)) (EApp (EVar "Some") (ELit (LInt 49999))))) (EApp (EVar "chunkSummary") (EVar "values"))))))) (EApp (EApp (EVar "mapErr") (EVar "D.errorMessage")) (EApp (EApp (EVar "D.decode") (EApp (EVar "D.list") (EVar "D.int"))) (EVar "input")))))))
(DTypeSig false "checkedElement" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyCon "Int")))))
(DFunDef false "checkedElement" ((PVar "seen") (PVar "j")) (EBlock (DoLet false false (PVar "expected") (EUnOp "!" (EVar "seen"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "+" (EVar "expected") (ELit (LInt 1))))) (DoExpr (EMatch (EVar "j") (arm (PCon "JInt" (PVar "n")) () (EIf (EBinOp "/=" (EVar "n") (EVar "expected")) (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EApp (EVar "CustomFailure") (ELit (LString "out of order"))))) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 32769))) (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EApp (EVar "CustomFailure") (ELit (LString "stop"))))) (EApp (EVar "Ok") (EVar "n"))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EApp (EVar "CustomFailure") (ELit (LString "expected integer"))))))))))
(DTest false "array decoding evaluates left to right and stops at the first failure" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "input") (EApp (EVar "JArray") (EApp (EApp (EVar "arrayMakeWith") (ELit (LInt 50000))) (ELam ((PVar "i")) (EApp (EVar "JInt") (EVar "i")))))) (DoLet false false (PVar "actual") (EApp (EApp (EVar "D.decode") (EApp (EVar "D.list") (EApp (EVar "D.DecoderE") (ELam ((PVar "j")) (EApp (EApp (EVar "checkedElement") (EVar "seen")) (EVar "j")))))) (EVar "input"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Index") (ELit (LInt 32769))))) (EApp (EVar "CustomFailure") (ELit (LString "stop")))))) (EVar "actual")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 32770))) (EUnOp "!" (EVar "seen"))))))))
(DTest false "a decode error displays as its message" (EApp (EApp (EVar "expectEqual") (ELit (LString "$[\"age\"]: expected integer, found string"))) (EApp (EMethodRef "display") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (ELit (LString "age"))))) (EApp (EApp (EVar "Expected") (ELit (LString "integer"))) (ELit (LString "string")))))))
(DTest false "members decodes an object's pairs in stored order, with the key in an error's path" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 2))) (ETuple (ELit (LString "a")) (ELit (LInt 1)))))) (EApp (EApp (EVar "D.decode") (EApp (EVar "D.members") (EVar "D.int"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "b")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "a")) (EApp (EVar "JInt") (ELit (LInt 1)))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EApp (EVar "D.decode") (EApp (EVar "D.members") (EVar "D.int"))) (EApp (EVar "jObject") (EListLit)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (ELit (LString "a"))))) (EApp (EApp (EVar "Expected") (ELit (LString "integer"))) (ELit (LString "string")))))) (EApp (EApp (EVar "D.decode") (EApp (EVar "D.members") (EVar "D.int"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "b")) (EApp (EVar "JInt") (ELit (LInt 2)))) (ETuple (ELit (LString "a")) (EApp (EVar "JString") (ELit (LString "x")))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EApp (EApp (EVar "Expected") (ELit (LString "object"))) (ELit (LString "array")))))) (EApp (EApp (EVar "D.decode") (EApp (EVar "D.members") (EVar "D.int"))) (EApp (EVar "jArray") (EListLit)))))))
(DTest false "a large object decodes without exhausting the evaluator stack" (EBlock (DoLet false false (PVar "input") (EApp (EVar "JObject") (EApp (EApp (EVar "arrayMakeWith") (ELit (LInt 50000))) (ELam ((PVar "i")) (ETuple (EApp (EVar "intToString") (EVar "i")) (EApp (EVar "JInt") (EVar "i"))))))) (DoExpr (EApp (EApp (EVar "expectOkThen") (ELam ((PVar "pairs")) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 50000)) (EApp (EVar "Some") (ETuple (ELit (LString "49999")) (ELit (LInt 49999)))))) (ETuple (EApp (EMethodRef "length") (EVar "pairs")) (EApp (EVar "last") (EVar "pairs")))))) (EApp (EApp (EVar "mapErr") (EVar "D.errorMessage")) (EApp (EApp (EVar "D.decode") (EApp (EVar "D.members") (EVar "D.int"))) (EVar "input")))))))
