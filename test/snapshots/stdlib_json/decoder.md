# META
source_lines=404
stages=DESUGAR,MARK
# SOURCE
{- | Composable decoders from JSON values to application types.

   `field`, `index`, and `list` preserve the location of an error as typed
   path segments. `optionalField` accepts an absent key; `nullable` accepts a
   JSON null. Either still rejects a value of the wrong type.

   A decoder for a record is a `defer` block that reads its fields in turn:

   ```medaka
   import json.decoder.{Decoder, field, int, string}

   data User = User { name : String, age : Int } deriving (Eq, Debug)

   user : Decoder User
   user = defer
     name <- field "name" string
     age <- field "age" int
     deferPure User { name = name, age = age }
   ```

   `decode (list user) doc` is then `Ok` with the users or `Err` with a
   `DecodeError`. The error has `Display`, so a script can end on it:
   `resultOrPanic "users" (decode (list user) doc)` panics with the path and
   the reason, `users: $[2]["age"]: expected integer, found string`.

   Each field lookup scans an object's members from the start. Array elements
   and composed decoders run from left to right and stop at the first error. -}

import core.{Display}
import json.{Json(..), get, render}
import array.{setInPlace}
import string.{join}

{- | A key or array index on the way from the root to a value. -}
-- Both constructors identify a successful path step, not a success or error.
-- lint-disable-next-line rule-clone-type
public export data PathSegment = Field String | Index Int deriving (Eq, Debug)

-- | The reason a value could not be decoded.
public export data DecodeProblem =
  | Expected String String
  | MissingField String
  | MissingIndex Int
  | CustomFailure String
  | NoAlternatives
  deriving (Eq, Debug)

-- | A failed decode, with a root-to-leaf path and its reason.
public export data DecodeError =
  DecodeError (List PathSegment) DecodeProblem
  deriving (Eq, Debug)

{- | Renders the location and reason for a failed decode.

   > let doc = JObject [|("age", JString "six")|] in mapErr errorMessage (decode (field "age" int) doc)
   Err "$[\"age\"]: expected integer, found string" -}
export
errorMessage : DecodeError -> String
errorMessage (DecodeError path problem) =
  let location = join "" (map renderSegment path)
  "$\{location}: \{renderProblem problem}"

renderSegment : PathSegment -> String
renderSegment (Field name) = "[" ++ render (JString name) ++ "]"
renderSegment (Index i) = "[" ++ intToString i ++ "]"

renderProblem : DecodeProblem -> String
renderProblem (Expected wanted found) = "expected \{wanted}, found \{found}"
renderProblem (MissingField name) = "missing field " ++ render (JString name)
renderProblem (MissingIndex i) =
  "index " ++ intToString i ++ " is out of bounds"
renderProblem (CustomFailure message) = message
renderProblem NoAlternatives = "no alternatives"

-- | The location and reason of a failed decode, as `errorMessage` renders them.
export impl Display DecodeError where
  display e = errorMessage e

-- | A decoder indexed by the effects performed when it runs.
public export data DecoderE (e : Effect) a =
  DecoderE (Json -> <e> Result DecodeError a)

-- | A decoder that performs no effects.
export type Decoder a = DecoderE <> a

-- | Runs a decoder on a JSON value.
--
-- > decode (deferMap (n => n + 1) (field "age" int)) (JObject [|("age", JInt 4)|])
-- Ok 5
export
decode : DecoderE e a -> Json -> <e> Result DecodeError a
decode (DecoderE f) value = f value

export impl DeferredMappable DecoderE where
  deferMap f decoder = DecoderE (j => map f (decode decoder j))

export impl DeferredApplicative DecoderE where
  deferPure a = DecoderE (_ => Ok a)
  deferAp functions arguments = DecoderE (j => decodeAp functions arguments j)

decodeAp : DecoderE e (a -> b) ->
  DecoderE e a ->
  Json ->
  <e> Result DecodeError b
decodeAp functions arguments j = do
  f <- decode functions j
  a <- decode arguments j
  Ok (f a)

export impl DeferredThenable DecoderE where
  deferThen decoder f = DecoderE (j => decodeThen decoder f j)

decodeThen : DecoderE e a ->
  (a -> <e> DecoderE e b) ->
  Json ->
  <e> Result DecodeError b
decodeThen decoder f j = do
  a <- decode decoder j
  decode (f a) j

kind : Json -> String
kind JNull = "null"
kind (JBool _) = "boolean"
kind (JInt _) = "integer"
kind (JFloat _) = "float"
kind (JString _) = "string"
kind (JArray _) = "array"
kind (JObject _) = "object"

expected : String -> Json -> Result DecodeError a
expected name value = Err (DecodeError [] (Expected name (kind value)))

prependPath : PathSegment -> Result DecodeError a -> Result DecodeError a
prependPath _ (Ok value) = Ok value
prependPath segment (Err (DecodeError path problem)) =
  Err (DecodeError (segment :: path) problem)

onDecoded : Result DecodeError a ->
  (a -> <e> Result DecodeError b) ->
  <e> Result DecodeError b
onDecoded (Err e) _ = Err e
onDecoded (Ok value) f = f value

{- | Decodes any JSON value unchanged.

   It keeps a part of a document for later, such as a payload whose shape
   depends on another field:

   ```medaka
   import json.{Json}
   import json.decoder.{Decoder, field, string, value}

   event : Decoder (String, Json)
   event = defer
     kind <- field "kind" string
     payload <- field "payload" value
     deferPure (kind, payload)
   ``` -}
export
value : DecoderE e Json
value = DecoderE (j => Ok j)

-- | Decodes a JSON string.
export
string : DecoderE e String
string = DecoderE decodeString

decodeString : Json -> Result DecodeError String
decodeString (JString s) = Ok s
decodeString j = expected "string" j

-- | Decodes a JSON integer.
export
int : DecoderE e Int
int = DecoderE decodeInt

decodeInt : Json -> Result DecodeError Int
decodeInt (JInt n) = Ok n
decodeInt j = expected "integer" j

{- | Decodes a JSON float, preserving the JSON integer/float distinction.

   > isErr (decode float (JInt 3))
   True -}
export
float : DecoderE e Float
float = DecoderE decodeFloat

decodeFloat : Json -> Result DecodeError Float
decodeFloat (JFloat n) = Ok n
decodeFloat j = expected "float" j

{- | Decodes a JSON integer or float as a float.

   > decode (list number) (JArray [|JInt 3, JFloat 0.5|])
   Ok [3.0, 0.5] -}
export
number : DecoderE e Float
number = DecoderE decodeNumber

decodeNumber : Json -> Result DecodeError Float
decodeNumber (JInt n) = Ok (intToFloat n)
decodeNumber (JFloat n) = Ok n
decodeNumber j = expected "number" j

-- | Decodes a JSON boolean.
export
bool : DecoderE e Bool
bool = DecoderE decodeBool

decodeBool : Json -> Result DecodeError Bool
decodeBool (JBool b) = Ok b
decodeBool j = expected "boolean" j

{- | Succeeds on null or decodes a non-null value.

   > decode (list (nullable int)) (JArray [|JInt 1, JNull|])
   Ok [Some 1, None] -}
export
nullable : DecoderE e a -> DecoderE e (Option a)
nullable decoder = DecoderE (j => decodeNullable decoder j)

decodeNullable : DecoderE e a -> Json -> <e> Result DecodeError (Option a)
decodeNullable _ JNull = Ok None
decodeNullable decoder j = map Some (decode decoder j)

{- | Decodes a required field of an object.

   > decode (field "user" (field "name" string)) (JObject [|("user", JObject [|("name", JString "ada")|])|])
   Ok "ada" -}
export
field : String -> DecoderE e a -> DecoderE e a
field key decoder = DecoderE (j => decodeField key decoder j)

decodeField : String -> DecoderE e a -> Json -> <e> Result DecodeError a
decodeField key decoder (j@(JObject _)) = match get key j
  None => Err (DecodeError [Field key] (MissingField key))
  Some item => prependPath (Field key) (decode decoder item)
decodeField _ _ j = expected "object" j

{- | Decodes an optional object field. A present null is decoded normally.

   > decode (optionalField "nick" string) (JObject [||])
   Ok None
   > isErr (decode (optionalField "nick" string) (JObject [|("nick", JNull)|]))
   True

   For a field that may be absent or null, decode `optionalField` with
   `nullable` inside it. -}
export
optionalField : String -> DecoderE e a -> DecoderE e (Option a)
optionalField key decoder = DecoderE (j => decodeOptionalField key decoder j)

decodeOptionalField : String ->
  DecoderE e a ->
  Json ->
  <e> Result DecodeError (Option a)
decodeOptionalField key decoder (j@(JObject _)) = match get key j
  None => Ok None
  Some item => map Some (prependPath (Field key) (decode decoder item))
decodeOptionalField _ _ j = expected "object" j

{- | Decodes an element at a zero-based array index.

   Some documents write a pair as an array, such as `["ada", 36]`:

   ```medaka
   import json.decoder.{Decoder, index, int, string}

   pair : Decoder (String, Int)
   pair = defer
     name <- index 0 string
     age <- index 1 int
     deferPure (name, age)
   ``` -}
export
index : Int -> DecoderE e a -> DecoderE e a
index i decoder = DecoderE (j => decodeIndex i decoder j)

decodeIndex : Int -> DecoderE e a -> Json -> <e> Result DecodeError a
decodeIndex i decoder (JArray items) =
  if i < 0 || i >= arrayLength items then
    Err (DecodeError [Index i] (MissingIndex i))
  else
    prependPath (Index i) (decode decoder items[i])
decodeIndex _ _ j = expected "array" j

{- | Decodes each element of a JSON array, in order.

   > decode (list string) (JArray [|JString "a", JString "b"|])
   Ok ["a", "b"] -}
export
list : DecoderE e a -> DecoderE e (List a)
list decoder = DecoderE (j => decodeList decoder j)

decodeList : DecoderE e a -> Json -> <e> Result DecodeError (List a)
decodeList decoder (JArray items) = decodeEach (arrayLength items) (i =>
  prependPath (Index i) (decode decoder items[i]))
decodeList _ j = expected "array" j

-- | Decodes each member of a JSON object, in stored order, as its key and its
-- decoded value.
--
-- > decode (members int) (JObject [|("a", JInt 1), ("b", JInt 2)|])
-- Ok [("a", 1), ("b", 2)]
export
members : DecoderE e a -> DecoderE e (List (String, a))
members decoder = DecoderE (j => decodeMembers decoder j)

decodeMembers : DecoderE e a ->
  Json ->
  <e> Result DecodeError (List (String, a))
decodeMembers decoder (JObject pairs) =
  decodeEach (arrayLength pairs) (i => decodeMember decoder pairs[i])
decodeMembers _ j = expected "object" j

decodeMember : DecoderE e a ->
  (String, Json) ->
  <e> Result DecodeError (String, a)
decodeMember decoder (key, item) =
  map (a => (key, a)) (prependPath (Field key) (decode decoder item))

-- `at 0` to `at (n - 1)`, run in that order, as a list, or the first error.
-- The work is split by halves, so a long array is decoded at a bounded depth.
decodeEach : Int ->
  (Int -> <e> Result DecodeError a) ->
  <e> Result DecodeError (List a)
decodeEach n at = start ()
  where
    start _ =
      if n == 0 then
        Ok []
      else
        onDecoded (at 0) (first =>
          let output = arrayMake n first
          finish output (fill output 1 n))
    finish _ (Err e) = Err e
    finish output (Ok _) = Ok (build output 0 n [])
    fill output lo hi =
      if hi - lo <= 64 then
        fillChunk output lo hi
      else
        let mid = lo + (hi - lo) / 2
        match fill output lo mid
          Err e => Err e
          Ok _ => fill output mid hi
    fillChunk output i hi =
      if i >= hi then
        Ok ()
      else match at i
        Err e => Err e
        Ok item =>
          setInPlace i item output
          fillChunk output (i + 1) hi
    build output lo hi tail =
      if hi - lo <= 64 then
        buildChunk output (hi - 1) lo tail
      else
        let mid = lo + (hi - lo) / 2
        let right = build output mid hi tail
        build output lo mid right
    buildChunk output i lo tail =
      if i < lo then tail else buildChunk output (i - 1) lo (output[i] :: tail)

{- | Tries each decoder until one succeeds. If all fail, returns the first error.

   > decode (list (oneOf [deferMap intToString int, string])) (JArray [|JInt 7, JString "x"|])
   Ok ["7", "x"] -}
export
oneOf : List (DecoderE e a) -> DecoderE e a
oneOf choices = DecoderE (j => decodeChoices choices j)

decodeChoices : List (DecoderE e a) -> Json -> <e> Result DecodeError a
decodeChoices [] _ = Err (DecodeError [] NoAlternatives)
decodeChoices (first :: rest) j = match decode first j
  Ok a => Ok a
  Err firstError => tryChoices rest firstError j

tryChoices : List (DecoderE e a) ->
  DecodeError ->
  Json ->
  <e> Result DecodeError a
tryChoices choices firstError j = go choices
  where
    go [] = Err firstError
    go (next :: rest) = match decode next j
      Ok a => Ok a
      Err _ => go rest

{- | Returns a decoder that fails with a custom message at the current path.

   It rejects a value that has the right type and a wrong content:

   ```medaka
   import json.decoder.{Decoder, failWith, int}

   port : Decoder Int
   port = defer
     n <- int
     if n > 0 && n < 65536 then deferPure n else failWith "expected a port"
   ``` -}
export
failWith : String -> DecoderE e a
failWith message = DecoderE (_ => Err (DecodeError [] (CustomFailure message)))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Display" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "get" false) (mem "render" false))))
(DUse false (UseGroup ("array") ((mem "setInPlace" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DData Public "PathSegment" () ((variant "Field" (ConPos (TyCon "String"))) (variant "Index" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "PathSegment")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Field" (PVar "$der$a0")) (PCon "Field" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Index" (PVar "$der$a0")) (PCon "Index" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "PathSegment")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Field" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Field ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Index" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Index ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "DecodeProblem" () ((variant "Expected" (ConPos (TyCon "String") (TyCon "String"))) (variant "MissingField" (ConPos (TyCon "String"))) (variant "MissingIndex" (ConPos (TyCon "Int"))) (variant "CustomFailure" (ConPos (TyCon "String"))) (variant "NoAlternatives" (ConPos))) ())
(DImpl true "Eq" ((TyCon "DecodeProblem")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Expected" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Expected" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "MissingField" (PVar "$der$a0")) (PCon "MissingField" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "MissingIndex" (PVar "$der$a0")) (PCon "MissingIndex" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "CustomFailure" (PVar "$der$a0")) (PCon "CustomFailure" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NoAlternatives") (PCon "NoAlternatives")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "DecodeProblem")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Expected" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Expected ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "MissingField" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MissingField ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "MissingIndex" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MissingIndex ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "CustomFailure" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "CustomFailure ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "NoAlternatives") () (ELit (LString "NoAlternatives")))))))
(DData Public "DecodeError" () ((variant "DecodeError" (ConPos (TyApp (TyCon "List") (TyCon "PathSegment")) (TyCon "DecodeProblem")))) ())
(DImpl true "Eq" ((TyCon "DecodeError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DecodeError" (PVar "$der$a0") (PVar "$der$a1")) (PCon "DecodeError" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "DecodeError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DecodeError" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DecodeError ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DTypeSig true "errorMessage" (TyFun (TyCon "DecodeError") (TyCon "String")))
(DFunDef false "errorMessage" ((PCon "DecodeError" (PVar "path") (PVar "problem"))) (EBlock (DoLet false false (PVar "location") (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "renderSegment")) (EVar "path")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "$")) (EApp (EVar "$core.display") (EVar "location"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "renderProblem") (EVar "problem")))) (ELit (LString ""))))))
(DTypeSig false "renderSegment" (TyFun (TyCon "PathSegment") (TyCon "String")))
(DFunDef false "renderSegment" ((PCon "Field" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "render") (EApp (EVar "JString") (EVar "name")))) (ELit (LString "]"))))
(DFunDef false "renderSegment" ((PCon "Index" (PVar "i"))) (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "intToString") (EVar "i"))) (ELit (LString "]"))))
(DTypeSig false "renderProblem" (TyFun (TyCon "DecodeProblem") (TyCon "String")))
(DFunDef false "renderProblem" ((PCon "Expected" (PVar "wanted") (PVar "found"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString ", found "))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString ""))))
(DFunDef false "renderProblem" ((PCon "MissingField" (PVar "name"))) (EBinOp "++" (ELit (LString "missing field ")) (EApp (EVar "render") (EApp (EVar "JString") (EVar "name")))))
(DFunDef false "renderProblem" ((PCon "MissingIndex" (PVar "i"))) (EBinOp "++" (EBinOp "++" (ELit (LString "index ")) (EApp (EVar "intToString") (EVar "i"))) (ELit (LString " is out of bounds"))))
(DFunDef false "renderProblem" ((PCon "CustomFailure" (PVar "message"))) (EVar "message"))
(DFunDef false "renderProblem" ((PCon "NoAlternatives")) (ELit (LString "no alternatives")))
(DImpl true "Display" ((TyCon "DecodeError")) () ((im "display" ((PVar "e")) (EApp (EVar "errorMessage") (EVar "e")))))
(DData Public "DecoderE" ("e" "a") ((variant "DecoderE" (ConPos (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a"))))))) ())
(DTypeAlias true "Decoder" ("a") (TyApp (TyApp (TyCon "DecoderE") (TyRow () None)) (TyVar "a")))
(DTypeSig true "decode" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a"))))))
(DFunDef false "decode" ((PCon "DecoderE" (PVar "f")) (PVar "value")) (EApp (EVar "f") (EVar "value")))
(DImpl true "DeferredMappable" ((TyCon "DecoderE")) () ((im "deferMap" ((PVar "f") (PVar "decoder")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EVar "map") (EVar "f")) (EApp (EApp (EVar "decode") (EVar "decoder")) (EVar "j"))))))))
(DImpl true "DeferredApplicative" ((TyCon "DecoderE")) () ((im "deferPure" ((PVar "a")) (EApp (EVar "DecoderE") (ELam (PWild) (EApp (EVar "Ok") (EVar "a"))))) (im "deferAp" ((PVar "functions") (PVar "arguments")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EApp (EVar "decodeAp") (EVar "functions")) (EVar "arguments")) (EVar "j")))))))
(DTypeSig false "decodeAp" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyFun (TyVar "a") (TyVar "b"))) (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "b")))))))
(DFunDef false "decodeAp" ((PVar "functions") (PVar "arguments") (PVar "j")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decode") (EVar "functions")) (EVar "j"))) (ELam ((PVar "f")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decode") (EVar "arguments")) (EVar "j"))) (ELam ((PVar "a")) (EApp (EVar "Ok") (EApp (EVar "f") (EVar "a"))))))))
(DImpl true "DeferredThenable" ((TyCon "DecoderE")) () ((im "deferThen" ((PVar "decoder") (PVar "f")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EApp (EVar "decodeThen") (EVar "decoder")) (EVar "f")) (EVar "j")))))))
(DTypeSig false "decodeThen" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "b")))) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "b")))))))
(DFunDef false "decodeThen" ((PVar "decoder") (PVar "f") (PVar "j")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decode") (EVar "decoder")) (EVar "j"))) (ELam ((PVar "a")) (EApp (EApp (EVar "decode") (EApp (EVar "f") (EVar "a"))) (EVar "j")))))
(DTypeSig false "kind" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "kind" ((PCon "JNull")) (ELit (LString "null")))
(DFunDef false "kind" ((PCon "JBool" PWild)) (ELit (LString "boolean")))
(DFunDef false "kind" ((PCon "JInt" PWild)) (ELit (LString "integer")))
(DFunDef false "kind" ((PCon "JFloat" PWild)) (ELit (LString "float")))
(DFunDef false "kind" ((PCon "JString" PWild)) (ELit (LString "string")))
(DFunDef false "kind" ((PCon "JArray" PWild)) (ELit (LString "array")))
(DFunDef false "kind" ((PCon "JObject" PWild)) (ELit (LString "object")))
(DTypeSig false "expected" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a")))))
(DFunDef false "expected" ((PVar "name") (PVar "value")) (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EApp (EApp (EVar "Expected") (EVar "name")) (EApp (EVar "kind") (EVar "value"))))))
(DTypeSig false "prependPath" (TyFun (TyCon "PathSegment") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a")))))
(DFunDef false "prependPath" (PWild (PCon "Ok" (PVar "value"))) (EApp (EVar "Ok") (EVar "value")))
(DFunDef false "prependPath" ((PVar "segment") (PCon "Err" (PCon "DecodeError" (PVar "path") (PVar "problem")))) (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EBinOp "::" (EVar "segment") (EVar "path"))) (EVar "problem"))))
(DTypeSig false "onDecoded" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a")) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "b")))) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "b"))))))
(DFunDef false "onDecoded" ((PCon "Err" (PVar "e")) PWild) (EApp (EVar "Err") (EVar "e")))
(DFunDef false "onDecoded" ((PCon "Ok" (PVar "value")) (PVar "f")) (EApp (EVar "f") (EVar "value")))
(DTypeSig true "value" (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyCon "Json")))
(DFunDef false "value" () (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EVar "Ok") (EVar "j")))))
(DTypeSig true "string" (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyCon "String")))
(DFunDef false "string" () (EApp (EVar "DecoderE") (EVar "decodeString")))
(DTypeSig false "decodeString" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyCon "String"))))
(DFunDef false "decodeString" ((PCon "JString" (PVar "s"))) (EApp (EVar "Ok") (EVar "s")))
(DFunDef false "decodeString" ((PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "string"))) (EVar "j")))
(DTypeSig true "int" (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyCon "Int")))
(DFunDef false "int" () (EApp (EVar "DecoderE") (EVar "decodeInt")))
(DTypeSig false "decodeInt" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyCon "Int"))))
(DFunDef false "decodeInt" ((PCon "JInt" (PVar "n"))) (EApp (EVar "Ok") (EVar "n")))
(DFunDef false "decodeInt" ((PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "integer"))) (EVar "j")))
(DTypeSig true "float" (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyCon "Float")))
(DFunDef false "float" () (EApp (EVar "DecoderE") (EVar "decodeFloat")))
(DTypeSig false "decodeFloat" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyCon "Float"))))
(DFunDef false "decodeFloat" ((PCon "JFloat" (PVar "n"))) (EApp (EVar "Ok") (EVar "n")))
(DFunDef false "decodeFloat" ((PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "float"))) (EVar "j")))
(DTypeSig true "number" (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyCon "Float")))
(DFunDef false "number" () (EApp (EVar "DecoderE") (EVar "decodeNumber")))
(DTypeSig false "decodeNumber" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyCon "Float"))))
(DFunDef false "decodeNumber" ((PCon "JInt" (PVar "n"))) (EApp (EVar "Ok") (EApp (EVar "intToFloat") (EVar "n"))))
(DFunDef false "decodeNumber" ((PCon "JFloat" (PVar "n"))) (EApp (EVar "Ok") (EVar "n")))
(DFunDef false "decodeNumber" ((PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "number"))) (EVar "j")))
(DTypeSig true "bool" (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "bool" () (EApp (EVar "DecoderE") (EVar "decodeBool")))
(DTypeSig false "decodeBool" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyCon "Bool"))))
(DFunDef false "decodeBool" ((PCon "JBool" (PVar "b"))) (EApp (EVar "Ok") (EVar "b")))
(DFunDef false "decodeBool" ((PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "boolean"))) (EVar "j")))
(DTypeSig true "nullable" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "nullable" ((PVar "decoder")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EVar "decodeNullable") (EVar "decoder")) (EVar "j")))))
(DTypeSig false "decodeNullable" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyApp (TyCon "Option") (TyVar "a")))))))
(DFunDef false "decodeNullable" (PWild (PCon "JNull")) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "decodeNullable" ((PVar "decoder") (PVar "j")) (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EApp (EVar "decode") (EVar "decoder")) (EVar "j"))))
(DTypeSig true "field" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")))))
(DFunDef false "field" ((PVar "key") (PVar "decoder")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EApp (EVar "decodeField") (EVar "key")) (EVar "decoder")) (EVar "j")))))
(DTypeSig false "decodeField" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a")))))))
(DFunDef false "decodeField" ((PVar "key") (PVar "decoder") (PAs "j" (PCon "JObject" PWild))) (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "j")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (EVar "key")))) (EApp (EVar "MissingField") (EVar "key"))))) (arm (PCon "Some" (PVar "item")) () (EApp (EApp (EVar "prependPath") (EApp (EVar "Field") (EVar "key"))) (EApp (EApp (EVar "decode") (EVar "decoder")) (EVar "item"))))))
(DFunDef false "decodeField" (PWild PWild (PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "object"))) (EVar "j")))
(DTypeSig true "optionalField" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "optionalField" ((PVar "key") (PVar "decoder")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EApp (EVar "decodeOptionalField") (EVar "key")) (EVar "decoder")) (EVar "j")))))
(DTypeSig false "decodeOptionalField" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyApp (TyCon "Option") (TyVar "a"))))))))
(DFunDef false "decodeOptionalField" ((PVar "key") (PVar "decoder") (PAs "j" (PCon "JObject" PWild))) (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "j")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Some" (PVar "item")) () (EApp (EApp (EVar "map") (EVar "Some")) (EApp (EApp (EVar "prependPath") (EApp (EVar "Field") (EVar "key"))) (EApp (EApp (EVar "decode") (EVar "decoder")) (EVar "item")))))))
(DFunDef false "decodeOptionalField" (PWild PWild (PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "object"))) (EVar "j")))
(DTypeSig true "index" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")))))
(DFunDef false "index" ((PVar "i") (PVar "decoder")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EApp (EVar "decodeIndex") (EVar "i")) (EVar "decoder")) (EVar "j")))))
(DTypeSig false "decodeIndex" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a")))))))
(DFunDef false "decodeIndex" ((PVar "i") (PVar "decoder") (PCon "JArray" (PVar "items"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "items")))) (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Index") (EVar "i")))) (EApp (EVar "MissingIndex") (EVar "i")))) (EApp (EApp (EVar "prependPath") (EApp (EVar "Index") (EVar "i"))) (EApp (EApp (EVar "decode") (EVar "decoder")) (EApp (EApp (EVar "$core.index") (EVar "items")) (EVar "i"))))))
(DFunDef false "decodeIndex" (PWild PWild (PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "array"))) (EVar "j")))
(DTypeSig true "list" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "list" ((PVar "decoder")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EVar "decodeList") (EVar "decoder")) (EVar "j")))))
(DTypeSig false "decodeList" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "decodeList" ((PVar "decoder") (PCon "JArray" (PVar "items"))) (EApp (EApp (EVar "decodeEach") (EApp (EVar "arrayLength") (EVar "items"))) (ELam ((PVar "i")) (EApp (EApp (EVar "prependPath") (EApp (EVar "Index") (EVar "i"))) (EApp (EApp (EVar "decode") (EVar "decoder")) (EApp (EApp (EVar "$core.index") (EVar "items")) (EVar "i")))))))
(DFunDef false "decodeList" (PWild (PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "array"))) (EVar "j")))
(DTypeSig true "members" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "members" ((PVar "decoder")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EVar "decodeMembers") (EVar "decoder")) (EVar "j")))))
(DTypeSig false "decodeMembers" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))))
(DFunDef false "decodeMembers" ((PVar "decoder") (PCon "JObject" (PVar "pairs"))) (EApp (EApp (EVar "decodeEach") (EApp (EVar "arrayLength") (EVar "pairs"))) (ELam ((PVar "i")) (EApp (EApp (EVar "decodeMember") (EVar "decoder")) (EApp (EApp (EVar "$core.index") (EVar "pairs")) (EVar "i"))))))
(DFunDef false "decodeMembers" (PWild (PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "object"))) (EVar "j")))
(DTypeSig false "decodeMember" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyTuple (TyCon "String") (TyCon "Json")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyTuple (TyCon "String") (TyVar "a")))))))
(DFunDef false "decodeMember" ((PVar "decoder") (PTuple (PVar "key") (PVar "item"))) (EApp (EApp (EVar "map") (ELam ((PVar "a")) (ETuple (EVar "key") (EVar "a")))) (EApp (EApp (EVar "prependPath") (EApp (EVar "Field") (EVar "key"))) (EApp (EApp (EVar "decode") (EVar "decoder")) (EVar "item")))))
(DTypeSig false "decodeEach" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a")))) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "decodeEach" ((PVar "n") (PVar "at")) (ELetGroup ((lgb "start" (clause (PWild) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Ok") (EListLit)) (EApp (EApp (EVar "onDecoded") (EApp (EVar "at") (ELit (LInt 0)))) (ELam ((PVar "first")) (EBlock (DoLet false false (PVar "output") (EApp (EApp (EVar "arrayMake") (EVar "n")) (EVar "first"))) (DoExpr (EApp (EApp (EVar "finish") (EVar "output")) (EApp (EApp (EApp (EVar "fill") (EVar "output")) (ELit (LInt 1))) (EVar "n")))))))))) (lgb "finish" (clause (PWild (PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EVar "e"))) (clause ((PVar "output") (PCon "Ok" PWild)) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "build") (EVar "output")) (ELit (LInt 0))) (EVar "n")) (EListLit))))) (lgb "fill" (clause ((PVar "output") (PVar "lo") (PVar "hi")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 64))) (EApp (EApp (EApp (EVar "fillChunk") (EVar "output")) (EVar "lo")) (EVar "hi")) (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "fill") (EVar "output")) (EVar "lo")) (EVar "mid")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EVar "fill") (EVar "output")) (EVar "mid")) (EVar "hi"))))))))) (lgb "fillChunk" (clause ((PVar "output") (PVar "i") (PVar "hi")) (EIf (EBinOp ">=" (EVar "i") (EVar "hi")) (EApp (EVar "Ok") (ELit LUnit)) (EMatch (EApp (EVar "at") (EVar "i")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "item")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "setInPlace") (EVar "i")) (EVar "item")) (EVar "output"))) (DoExpr (EApp (EApp (EApp (EVar "fillChunk") (EVar "output")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "hi"))))))))) (lgb "build" (clause ((PVar "output") (PVar "lo") (PVar "hi") (PVar "tail")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 64))) (EApp (EApp (EApp (EApp (EVar "buildChunk") (EVar "output")) (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EVar "lo")) (EVar "tail")) (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoLet false false (PVar "right") (EApp (EApp (EApp (EApp (EVar "build") (EVar "output")) (EVar "mid")) (EVar "hi")) (EVar "tail"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "build") (EVar "output")) (EVar "lo")) (EVar "mid")) (EVar "right"))))))) (lgb "buildChunk" (clause ((PVar "output") (PVar "i") (PVar "lo") (PVar "tail")) (EIf (EBinOp "<" (EVar "i") (EVar "lo")) (EVar "tail") (EApp (EApp (EApp (EApp (EVar "buildChunk") (EVar "output")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "lo")) (EBinOp "::" (EApp (EApp (EVar "$core.index") (EVar "output")) (EVar "i")) (EVar "tail"))))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig true "oneOf" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a"))))
(DFunDef false "oneOf" ((PVar "choices")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EVar "decodeChoices") (EVar "choices")) (EVar "j")))))
(DTypeSig false "decodeChoices" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a"))) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a"))))))
(DFunDef false "decodeChoices" ((PList) PWild) (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EVar "NoAlternatives"))))
(DFunDef false "decodeChoices" ((PCons (PVar "first") (PVar "rest")) (PVar "j")) (EMatch (EApp (EApp (EVar "decode") (EVar "first")) (EVar "j")) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "Ok") (EVar "a"))) (arm (PCon "Err" (PVar "firstError")) () (EApp (EApp (EApp (EVar "tryChoices") (EVar "rest")) (EVar "firstError")) (EVar "j")))))
(DTypeSig false "tryChoices" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a"))) (TyFun (TyCon "DecodeError") (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a")))))))
(DFunDef false "tryChoices" ((PVar "choices") (PVar "firstError") (PVar "j")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Err") (EVar "firstError"))) (clause ((PCons (PVar "next") (PVar "rest"))) (EMatch (EApp (EApp (EVar "decode") (EVar "next")) (EVar "j")) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "Ok") (EVar "a"))) (arm (PCon "Err" PWild) () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "choices"))))
(DTypeSig true "failWith" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a"))))
(DFunDef false "failWith" ((PVar "message")) (EApp (EVar "DecoderE") (ELam (PWild) (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EApp (EVar "CustomFailure") (EVar "message")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Display" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "get" false) (mem "render" false))))
(DUse false (UseGroup ("array") ((mem "setInPlace" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DData Public "PathSegment" () ((variant "Field" (ConPos (TyCon "String"))) (variant "Index" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "PathSegment")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Field" (PVar "$der$a0")) (PCon "Field" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "Index" (PVar "$der$a0")) (PCon "Index" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "PathSegment")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Field" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Field ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Index" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Index ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DData Public "DecodeProblem" () ((variant "Expected" (ConPos (TyCon "String") (TyCon "String"))) (variant "MissingField" (ConPos (TyCon "String"))) (variant "MissingIndex" (ConPos (TyCon "Int"))) (variant "CustomFailure" (ConPos (TyCon "String"))) (variant "NoAlternatives" (ConPos))) ())
(DImpl true "Eq" ((TyCon "DecodeProblem")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Expected" (PVar "$der$a0") (PVar "$der$a1")) (PCon "Expected" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1")))) (arm (PTuple (PCon "MissingField" (PVar "$der$a0")) (PCon "MissingField" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "MissingIndex" (PVar "$der$a0")) (PCon "MissingIndex" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "CustomFailure" (PVar "$der$a0")) (PCon "CustomFailure" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0"))) (arm (PTuple (PCon "NoAlternatives") (PCon "NoAlternatives")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "DecodeProblem")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Expected" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Expected ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1"))))) (arm (PCon "MissingField" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MissingField ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "MissingIndex" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "MissingIndex ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "CustomFailure" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "CustomFailure ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "NoAlternatives") () (ELit (LString "NoAlternatives")))))))
(DData Public "DecodeError" () ((variant "DecodeError" (ConPos (TyApp (TyCon "List") (TyCon "PathSegment")) (TyCon "DecodeProblem")))) ())
(DImpl true "Eq" ((TyCon "DecodeError")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "DecodeError" (PVar "$der$a0") (PVar "$der$a1")) (PCon "DecodeError" (PVar "$der$b0") (PVar "$der$b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "DecodeError")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "DecodeError" (PVar "$der$a0") (PVar "$der$a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DecodeError ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a1")))))))))
(DTypeSig true "errorMessage" (TyFun (TyCon "DecodeError") (TyCon "String")))
(DFunDef false "errorMessage" ((PCon "DecodeError" (PVar "path") (PVar "problem"))) (EBlock (DoLet false false (PVar "location") (EApp (EApp (EVar "join") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "renderSegment")) (EVar "path")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "$")) (EApp (EVar "$core.display") (EVar "location"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "renderProblem") (EVar "problem")))) (ELit (LString ""))))))
(DTypeSig false "renderSegment" (TyFun (TyCon "PathSegment") (TyCon "String")))
(DFunDef false "renderSegment" ((PCon "Field" (PVar "name"))) (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "render") (EApp (EVar "JString") (EVar "name")))) (ELit (LString "]"))))
(DFunDef false "renderSegment" ((PCon "Index" (PVar "i"))) (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "intToString") (EVar "i"))) (ELit (LString "]"))))
(DTypeSig false "renderProblem" (TyFun (TyCon "DecodeProblem") (TyCon "String")))
(DFunDef false "renderProblem" ((PCon "Expected" (PVar "wanted") (PVar "found"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "expected ")) (EApp (EVar "$core.display") (EVar "wanted"))) (ELit (LString ", found "))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString ""))))
(DFunDef false "renderProblem" ((PCon "MissingField" (PVar "name"))) (EBinOp "++" (ELit (LString "missing field ")) (EApp (EVar "render") (EApp (EVar "JString") (EVar "name")))))
(DFunDef false "renderProblem" ((PCon "MissingIndex" (PVar "i"))) (EBinOp "++" (EBinOp "++" (ELit (LString "index ")) (EApp (EVar "intToString") (EVar "i"))) (ELit (LString " is out of bounds"))))
(DFunDef false "renderProblem" ((PCon "CustomFailure" (PVar "message"))) (EVar "message"))
(DFunDef false "renderProblem" ((PCon "NoAlternatives")) (ELit (LString "no alternatives")))
(DImpl true "Display" ((TyCon "DecodeError")) () ((im "display" ((PVar "e")) (EApp (EVar "errorMessage") (EVar "e")))))
(DData Public "DecoderE" ("e" "a") ((variant "DecoderE" (ConPos (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a"))))))) ())
(DTypeAlias true "Decoder" ("a") (TyApp (TyApp (TyCon "DecoderE") (TyRow () None)) (TyVar "a")))
(DTypeSig true "decode" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a"))))))
(DFunDef false "decode" ((PCon "DecoderE" (PVar "f")) (PVar "value")) (EApp (EVar "f") (EVar "value")))
(DImpl true "DeferredMappable" ((TyCon "DecoderE")) () ((im "deferMap" ((PVar "f") (PVar "decoder")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EMethodRef "map") (EVar "f")) (EApp (EApp (EVar "decode") (EVar "decoder")) (EVar "j"))))))))
(DImpl true "DeferredApplicative" ((TyCon "DecoderE")) () ((im "deferPure" ((PVar "a")) (EApp (EVar "DecoderE") (ELam (PWild) (EApp (EVar "Ok") (EVar "a"))))) (im "deferAp" ((PVar "functions") (PVar "arguments")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EApp (EVar "decodeAp") (EVar "functions")) (EVar "arguments")) (EVar "j")))))))
(DTypeSig false "decodeAp" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyFun (TyVar "a") (TyVar "b"))) (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "b")))))))
(DFunDef false "decodeAp" ((PVar "functions") (PVar "arguments") (PVar "j")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decode") (EVar "functions")) (EVar "j"))) (ELam ((PVar "f")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decode") (EVar "arguments")) (EVar "j"))) (ELam ((PVar "a")) (EApp (EVar "Ok") (EApp (EVar "f") (EVar "a"))))))))
(DImpl true "DeferredThenable" ((TyCon "DecoderE")) () ((im "deferThen" ((PVar "decoder") (PVar "f")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EApp (EVar "decodeThen") (EVar "decoder")) (EVar "f")) (EVar "j")))))))
(DTypeSig false "decodeThen" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "b")))) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "b")))))))
(DFunDef false "decodeThen" ((PVar "decoder") (PVar "f") (PVar "j")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "decode") (EVar "decoder")) (EVar "j"))) (ELam ((PVar "a")) (EApp (EApp (EVar "decode") (EApp (EVar "f") (EVar "a"))) (EVar "j")))))
(DTypeSig false "kind" (TyFun (TyCon "Json") (TyCon "String")))
(DFunDef false "kind" ((PCon "JNull")) (ELit (LString "null")))
(DFunDef false "kind" ((PCon "JBool" PWild)) (ELit (LString "boolean")))
(DFunDef false "kind" ((PCon "JInt" PWild)) (ELit (LString "integer")))
(DFunDef false "kind" ((PCon "JFloat" PWild)) (ELit (LString "float")))
(DFunDef false "kind" ((PCon "JString" PWild)) (ELit (LString "string")))
(DFunDef false "kind" ((PCon "JArray" PWild)) (ELit (LString "array")))
(DFunDef false "kind" ((PCon "JObject" PWild)) (ELit (LString "object")))
(DTypeSig false "expected" (TyFun (TyCon "String") (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a")))))
(DFunDef false "expected" ((PVar "name") (PVar "value")) (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EApp (EApp (EVar "Expected") (EVar "name")) (EApp (EVar "kind") (EVar "value"))))))
(DTypeSig false "prependPath" (TyFun (TyCon "PathSegment") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a")) (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a")))))
(DFunDef false "prependPath" (PWild (PCon "Ok" (PVar "value"))) (EApp (EVar "Ok") (EVar "value")))
(DFunDef false "prependPath" ((PVar "segment") (PCon "Err" (PCon "DecodeError" (PVar "path") (PVar "problem")))) (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EBinOp "::" (EVar "segment") (EVar "path"))) (EVar "problem"))))
(DTypeSig false "onDecoded" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a")) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "b")))) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "b"))))))
(DFunDef false "onDecoded" ((PCon "Err" (PVar "e")) PWild) (EApp (EVar "Err") (EVar "e")))
(DFunDef false "onDecoded" ((PCon "Ok" (PVar "value")) (PVar "f")) (EApp (EVar "f") (EVar "value")))
(DTypeSig true "value" (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyCon "Json")))
(DFunDef false "value" () (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EVar "Ok") (EVar "j")))))
(DTypeSig true "string" (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyCon "String")))
(DFunDef false "string" () (EApp (EVar "DecoderE") (EVar "decodeString")))
(DTypeSig false "decodeString" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyCon "String"))))
(DFunDef false "decodeString" ((PCon "JString" (PVar "s"))) (EApp (EVar "Ok") (EVar "s")))
(DFunDef false "decodeString" ((PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "string"))) (EVar "j")))
(DTypeSig true "int" (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyCon "Int")))
(DFunDef false "int" () (EApp (EVar "DecoderE") (EVar "decodeInt")))
(DTypeSig false "decodeInt" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyCon "Int"))))
(DFunDef false "decodeInt" ((PCon "JInt" (PVar "n"))) (EApp (EVar "Ok") (EVar "n")))
(DFunDef false "decodeInt" ((PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "integer"))) (EVar "j")))
(DTypeSig true "float" (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyCon "Float")))
(DFunDef false "float" () (EApp (EVar "DecoderE") (EVar "decodeFloat")))
(DTypeSig false "decodeFloat" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyCon "Float"))))
(DFunDef false "decodeFloat" ((PCon "JFloat" (PVar "n"))) (EApp (EVar "Ok") (EVar "n")))
(DFunDef false "decodeFloat" ((PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "float"))) (EVar "j")))
(DTypeSig true "number" (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyCon "Float")))
(DFunDef false "number" () (EApp (EVar "DecoderE") (EVar "decodeNumber")))
(DTypeSig false "decodeNumber" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyCon "Float"))))
(DFunDef false "decodeNumber" ((PCon "JInt" (PVar "n"))) (EApp (EVar "Ok") (EApp (EVar "intToFloat") (EVar "n"))))
(DFunDef false "decodeNumber" ((PCon "JFloat" (PVar "n"))) (EApp (EVar "Ok") (EVar "n")))
(DFunDef false "decodeNumber" ((PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "number"))) (EVar "j")))
(DTypeSig true "bool" (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyCon "Bool")))
(DFunDef false "bool" () (EApp (EVar "DecoderE") (EVar "decodeBool")))
(DTypeSig false "decodeBool" (TyFun (TyCon "Json") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyCon "Bool"))))
(DFunDef false "decodeBool" ((PCon "JBool" (PVar "b"))) (EApp (EVar "Ok") (EVar "b")))
(DFunDef false "decodeBool" ((PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "boolean"))) (EVar "j")))
(DTypeSig true "nullable" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "nullable" ((PVar "decoder")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EVar "decodeNullable") (EVar "decoder")) (EVar "j")))))
(DTypeSig false "decodeNullable" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyApp (TyCon "Option") (TyVar "a")))))))
(DFunDef false "decodeNullable" (PWild (PCon "JNull")) (EApp (EVar "Ok") (EVar "None")))
(DFunDef false "decodeNullable" ((PVar "decoder") (PVar "j")) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EApp (EVar "decode") (EVar "decoder")) (EVar "j"))))
(DTypeSig true "field" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")))))
(DFunDef false "field" ((PVar "key") (PVar "decoder")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EApp (EVar "decodeField") (EVar "key")) (EVar "decoder")) (EVar "j")))))
(DTypeSig false "decodeField" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a")))))))
(DFunDef false "decodeField" ((PVar "key") (PVar "decoder") (PAs "j" (PCon "JObject" PWild))) (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "j")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Field") (EVar "key")))) (EApp (EVar "MissingField") (EVar "key"))))) (arm (PCon "Some" (PVar "item")) () (EApp (EApp (EVar "prependPath") (EApp (EVar "Field") (EVar "key"))) (EApp (EApp (EVar "decode") (EVar "decoder")) (EVar "item"))))))
(DFunDef false "decodeField" (PWild PWild (PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "object"))) (EVar "j")))
(DTypeSig true "optionalField" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "optionalField" ((PVar "key") (PVar "decoder")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EApp (EVar "decodeOptionalField") (EVar "key")) (EVar "decoder")) (EVar "j")))))
(DTypeSig false "decodeOptionalField" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyApp (TyCon "Option") (TyVar "a"))))))))
(DFunDef false "decodeOptionalField" ((PVar "key") (PVar "decoder") (PAs "j" (PCon "JObject" PWild))) (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "j")) (arm (PCon "None") () (EApp (EVar "Ok") (EVar "None"))) (arm (PCon "Some" (PVar "item")) () (EApp (EApp (EMethodRef "map") (EVar "Some")) (EApp (EApp (EVar "prependPath") (EApp (EVar "Field") (EVar "key"))) (EApp (EApp (EVar "decode") (EVar "decoder")) (EVar "item")))))))
(DFunDef false "decodeOptionalField" (PWild PWild (PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "object"))) (EVar "j")))
(DTypeSig true "index#shadow" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")))))
(DFunDef false "index#shadow" ((PVar "i") (PVar "decoder")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EApp (EVar "decodeIndex") (EVar "i")) (EVar "decoder")) (EVar "j")))))
(DTypeSig false "decodeIndex" (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a")))))))
(DFunDef false "decodeIndex" ((PVar "i") (PVar "decoder") (PCon "JArray" (PVar "items"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "items")))) (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit (EApp (EVar "Index") (EVar "i")))) (EApp (EVar "MissingIndex") (EVar "i")))) (EApp (EApp (EVar "prependPath") (EApp (EVar "Index") (EVar "i"))) (EApp (EApp (EVar "decode") (EVar "decoder")) (EApp (EApp (EVar "$core.index") (EVar "items")) (EVar "i"))))))
(DFunDef false "decodeIndex" (PWild PWild (PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "array"))) (EVar "j")))
(DTypeSig true "list" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "list" ((PVar "decoder")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EVar "decodeList") (EVar "decoder")) (EVar "j")))))
(DTypeSig false "decodeList" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "decodeList" ((PVar "decoder") (PCon "JArray" (PVar "items"))) (EApp (EApp (EVar "decodeEach") (EApp (EVar "arrayLength") (EVar "items"))) (ELam ((PVar "i")) (EApp (EApp (EVar "prependPath") (EApp (EVar "Index") (EVar "i"))) (EApp (EApp (EVar "decode") (EVar "decoder")) (EApp (EApp (EVar "$core.index") (EVar "items")) (EVar "i")))))))
(DFunDef false "decodeList" (PWild (PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "array"))) (EVar "j")))
(DTypeSig true "members" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "members" ((PVar "decoder")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EVar "decodeMembers") (EVar "decoder")) (EVar "j")))))
(DTypeSig false "decodeMembers" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))))
(DFunDef false "decodeMembers" ((PVar "decoder") (PCon "JObject" (PVar "pairs"))) (EApp (EApp (EVar "decodeEach") (EApp (EVar "arrayLength") (EVar "pairs"))) (ELam ((PVar "i")) (EApp (EApp (EVar "decodeMember") (EVar "decoder")) (EApp (EApp (EVar "$core.index") (EVar "pairs")) (EVar "i"))))))
(DFunDef false "decodeMembers" (PWild (PVar "j")) (EApp (EApp (EVar "expected") (ELit (LString "object"))) (EVar "j")))
(DTypeSig false "decodeMember" (TyFun (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a")) (TyFun (TyTuple (TyCon "String") (TyCon "Json")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyTuple (TyCon "String") (TyVar "a")))))))
(DFunDef false "decodeMember" ((PVar "decoder") (PTuple (PVar "key") (PVar "item"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (ETuple (EVar "key") (EVar "a")))) (EApp (EApp (EVar "prependPath") (EApp (EVar "Field") (EVar "key"))) (EApp (EApp (EVar "decode") (EVar "decoder")) (EVar "item")))))
(DTypeSig false "decodeEach" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a")))) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "decodeEach" ((PVar "n") (PVar "at")) (ELetGroup ((lgb "start" (clause (PWild) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Ok") (EListLit)) (EApp (EApp (EVar "onDecoded") (EApp (EVar "at") (ELit (LInt 0)))) (ELam ((PVar "first")) (EBlock (DoLet false false (PVar "output") (EApp (EApp (EVar "arrayMake") (EVar "n")) (EVar "first"))) (DoExpr (EApp (EApp (EVar "finish") (EVar "output")) (EApp (EApp (EApp (EVar "fill") (EVar "output")) (ELit (LInt 1))) (EVar "n")))))))))) (lgb "finish" (clause (PWild (PCon "Err" (PVar "e"))) (EApp (EVar "Err") (EVar "e"))) (clause ((PVar "output") (PCon "Ok" PWild)) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "build") (EVar "output")) (ELit (LInt 0))) (EVar "n")) (EListLit))))) (lgb "fill" (clause ((PVar "output") (PVar "lo") (PVar "hi")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 64))) (EApp (EApp (EApp (EVar "fillChunk") (EVar "output")) (EVar "lo")) (EVar "hi")) (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "fill") (EVar "output")) (EVar "lo")) (EVar "mid")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EVar "fill") (EVar "output")) (EVar "mid")) (EVar "hi"))))))))) (lgb "fillChunk" (clause ((PVar "output") (PVar "i") (PVar "hi")) (EIf (EBinOp ">=" (EVar "i") (EVar "hi")) (EApp (EVar "Ok") (ELit LUnit)) (EMatch (EApp (EVar "at") (EVar "i")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e"))) (arm (PCon "Ok" (PVar "item")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "setInPlace") (EVar "i")) (EVar "item")) (EVar "output"))) (DoExpr (EApp (EApp (EApp (EVar "fillChunk") (EVar "output")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "hi"))))))))) (lgb "build" (clause ((PVar "output") (PVar "lo") (PVar "hi") (PVar "tail")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 64))) (EApp (EApp (EApp (EApp (EVar "buildChunk") (EVar "output")) (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EVar "lo")) (EVar "tail")) (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoLet false false (PVar "right") (EApp (EApp (EApp (EApp (EVar "build") (EVar "output")) (EVar "mid")) (EVar "hi")) (EVar "tail"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "build") (EVar "output")) (EVar "lo")) (EVar "mid")) (EVar "right"))))))) (lgb "buildChunk" (clause ((PVar "output") (PVar "i") (PVar "lo") (PVar "tail")) (EIf (EBinOp "<" (EVar "i") (EVar "lo")) (EVar "tail") (EApp (EApp (EApp (EApp (EVar "buildChunk") (EVar "output")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EVar "lo")) (EBinOp "::" (EApp (EApp (EVar "$core.index") (EVar "output")) (EVar "i")) (EVar "tail"))))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig true "oneOf" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a"))) (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a"))))
(DFunDef false "oneOf" ((PVar "choices")) (EApp (EVar "DecoderE") (ELam ((PVar "j")) (EApp (EApp (EVar "decodeChoices") (EVar "choices")) (EVar "j")))))
(DTypeSig false "decodeChoices" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a"))) (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a"))))))
(DFunDef false "decodeChoices" ((PList) PWild) (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EVar "NoAlternatives"))))
(DFunDef false "decodeChoices" ((PCons (PVar "first") (PVar "rest")) (PVar "j")) (EMatch (EApp (EApp (EVar "decode") (EVar "first")) (EVar "j")) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "Ok") (EVar "a"))) (arm (PCon "Err" (PVar "firstError")) () (EApp (EApp (EApp (EVar "tryChoices") (EVar "rest")) (EVar "firstError")) (EVar "j")))))
(DTypeSig false "tryChoices" (TyFun (TyApp (TyCon "List") (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a"))) (TyFun (TyCon "DecodeError") (TyFun (TyCon "Json") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "DecodeError")) (TyVar "a")))))))
(DFunDef false "tryChoices" ((PVar "choices") (PVar "firstError") (PVar "j")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Err") (EVar "firstError"))) (clause ((PCons (PVar "next") (PVar "rest"))) (EMatch (EApp (EApp (EVar "decode") (EVar "next")) (EVar "j")) (arm (PCon "Ok" (PVar "a")) () (EApp (EVar "Ok") (EVar "a"))) (arm (PCon "Err" PWild) () (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "choices"))))
(DTypeSig true "failWith" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "DecoderE") (TyVar "e")) (TyVar "a"))))
(DFunDef false "failWith" ((PVar "message")) (EApp (EVar "DecoderE") (ELam (PWild) (EApp (EVar "Err") (EApp (EApp (EVar "DecodeError") (EListLit)) (EApp (EVar "CustomFailure") (EVar "message")))))))
