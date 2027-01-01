# json.decoder

Composable decoders from JSON values to application types.

Import it in either form:

```
import json.decoder                   -- Decoder.field
import json.decoder.{Decoder, field}  -- field
```

`field`, `index`, and `list` preserve the location of an error as typed
path segments. `optionalField` accepts an absent key; `nullable` accepts a
JSON null. Either still rejects a value of the wrong type.

A decoder for a record is a `defer` block that reads its fields in turn:

```medaka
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
and composed decoders run from left to right and stop at the first error.

## `PathSegment`

```
data PathSegment
  = Field String
  | Index Int
```

A key or array index on the way from the root to a value.

Instances: `Eq`, `Debug`

[Source of `PathSegment`](../../stdlib/json/decoder.mdk#L35)

## `DecodeProblem`

```
data DecodeProblem
  = Expected String String
  | MissingField String
  | MissingIndex Int
  | CustomFailure String
  | NoAlternatives
```

The reason a value could not be decoded.

Instances: `Eq`, `Debug`

[Source of `DecodeProblem`](../../stdlib/json/decoder.mdk#L38)

## `DecodeError`

```
data DecodeError
  = DecodeError (List PathSegment) DecodeProblem
```

Types: [`PathSegment`](#pathsegment), [`DecodeProblem`](#decodeproblem)

A failed decode, with a root-to-leaf path and its reason.

Instances: `Eq`, `Debug`, [`Display`](#display-decodeerror)

[Source of `DecodeError`](../../stdlib/json/decoder.mdk#L47)

## `errorMessage`

```
errorMessage : DecodeError -> String
```

Types: [`DecodeError`](#decodeerror)

Renders the location and reason for a failed decode.

[Source of `errorMessage`](../../stdlib/json/decoder.mdk#L52)

## `DecoderE`

```
data DecoderE (e : Effect) a
  = DecoderE (Json -> <e> Result DecodeError a)
```

Types: [`Json`](json.md#json-1), [`Result`](core.md#result), [`DecodeError`](#decodeerror)

A decoder indexed by the effects performed when it runs.

Instances: `DeferredMappable`, `DeferredApplicative`, `DeferredThenable`

[Source of `DecoderE`](../../stdlib/json/decoder.mdk#L75)

## `Decoder`

```
type Decoder a = DecoderE <> a
```

Types: [`DecoderE`](#decodere)

A decoder that performs no effects.

[Source of `Decoder`](../../stdlib/json/decoder.mdk#L79)

## `decode`

```
decode : DecoderE e a -> Json -> <e> Result DecodeError a
decode _ value
```

Types: [`DecoderE`](#decodere), [`Json`](json.md#json-1), [`Result`](core.md#result), [`DecodeError`](#decodeerror)

Runs a decoder on a JSON value.

```medaka
> decode (deferMap (n => n + 1) (field "age" int)) (JObject [|("age", JInt 4)|])
Ok 5
```

[Source of `decode`](../../stdlib/json/decoder.mdk#L85)

## `value`

```
value : DecoderE e Json
```

Types: [`DecoderE`](#decodere), [`Json`](json.md#json-1)

Decodes any JSON value unchanged.

[Source of `value`](../../stdlib/json/decoder.mdk#L140)

## `string`

```
string : DecoderE e String
```

Types: [`DecoderE`](#decodere)

Decodes a JSON string.

[Source of `string`](../../stdlib/json/decoder.mdk#L145)

## `int`

```
int : DecoderE e Int
```

Types: [`DecoderE`](#decodere)

Decodes a JSON integer.

[Source of `int`](../../stdlib/json/decoder.mdk#L154)

## `float`

```
float : DecoderE e Float
```

Types: [`DecoderE`](#decodere)

Decodes a JSON float, preserving the JSON integer/float distinction.

[Source of `float`](../../stdlib/json/decoder.mdk#L163)

## `number`

```
number : DecoderE e Float
```

Types: [`DecoderE`](#decodere)

Decodes a JSON integer or float as a float.

[Source of `number`](../../stdlib/json/decoder.mdk#L172)

## `bool`

```
bool : DecoderE e Bool
```

Types: [`DecoderE`](#decodere)

Decodes a JSON boolean.

[Source of `bool`](../../stdlib/json/decoder.mdk#L182)

## `nullable`

```
nullable : DecoderE e a -> DecoderE e (Option a)
nullable decoder
```

Types: [`DecoderE`](#decodere), [`Option`](core.md#option)

Succeeds on null or decodes a non-null value.

[Source of `nullable`](../../stdlib/json/decoder.mdk#L191)

## `field`

```
field : String -> DecoderE e a -> DecoderE e a
field key decoder
```

Types: [`DecoderE`](#decodere)

Decodes a required field of an object.

[Source of `field`](../../stdlib/json/decoder.mdk#L200)

## `optionalField`

```
optionalField : String -> DecoderE e a -> DecoderE e (Option a)
optionalField key decoder
```

Types: [`DecoderE`](#decodere), [`Option`](core.md#option)

Decodes an optional object field. A present null is decoded normally.

[Source of `optionalField`](../../stdlib/json/decoder.mdk#L211)

## `index`

```
index : Int -> DecoderE e a -> DecoderE e a
index i decoder
```

Types: [`DecoderE`](#decodere)

Decodes an element at a zero-based array index.

[Source of `index`](../../stdlib/json/decoder.mdk#L225)

## `list`

```
list : DecoderE e a -> DecoderE e (List a)
list decoder
```

Types: [`DecoderE`](#decodere)

Decodes each element of a JSON array, in order.

[Source of `list`](../../stdlib/json/decoder.mdk#L238)

## `members`

```
members : DecoderE e a -> DecoderE e (List (String, a))
members decoder
```

Types: [`DecoderE`](#decodere)

Decodes each member of a JSON object, in stored order, as its key and its
decoded value.

```medaka
> decode (members int) (JObject [|("a", JInt 1), ("b", JInt 2)|])
Ok [("a", 1), ("b", 2)]
```

[Source of `members`](../../stdlib/json/decoder.mdk#L252)

## `oneOf`

```
oneOf : List (DecoderE e a) -> DecoderE e a
oneOf choices
```

Types: [`DecoderE`](#decodere)

Tries each decoder until one succeeds. If all fail, returns the first error.

[Source of `oneOf`](../../stdlib/json/decoder.mdk#L312)

## `failWith`

```
failWith : String -> DecoderE e a
failWith message
```

Types: [`DecoderE`](#decodere)

Returns a decoder that fails with a custom message at the current path.

[Source of `failWith`](../../stdlib/json/decoder.mdk#L334)

## Instances

### `Display DecodeError`

```
impl Display DecodeError
```

Types: [`Display`](core.md#display), [`DecodeError`](#decodeerror)

The location and reason of a failed decode, as `errorMessage` renders them.

[Source of `Display DecodeError`](../../stdlib/json/decoder.mdk#L71)

