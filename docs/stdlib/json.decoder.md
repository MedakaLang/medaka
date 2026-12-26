# json.decoder

Composable decoders from JSON values to application types.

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

## `DecodeError`

```
data DecodeError
  = DecodeError (List PathSegment) DecodeProblem
```

A failed decode, with a root-to-leaf path and its reason.

Instances: `Eq`, `Debug`, [`Display`](#display-decodeerror)

## `errorMessage`

```
errorMessage : DecodeError -> String
```

Renders the location and reason for a failed decode.

## `DecoderE`

```
data DecoderE (e : Effect) a
  = DecoderE (Json -> <e> Result DecodeError a)
```

A decoder indexed by the effects performed when it runs.

Instances: `DeferredMappable`, `DeferredApplicative`, `DeferredThenable`

## `Decoder`

```
type Decoder a = DecoderE <> a
```

A decoder that performs no effects.

## `decode`

```
decode : DecoderE e a -> Json -> <e> Result DecodeError a
decode _ value
```

Runs a decoder on a JSON value.

```medaka
> decode (deferMap (n => n + 1) (field "age" int)) (JObject [|("age", JInt 4)|])
Ok 5
```

## `value`

```
value : DecoderE e Json
```

Decodes any JSON value unchanged.

## `string`

```
string : DecoderE e String
```

Decodes a JSON string.

## `int`

```
int : DecoderE e Int
```

Decodes a JSON integer.

## `float`

```
float : DecoderE e Float
```

Decodes a JSON float, preserving the JSON integer/float distinction.

## `number`

```
number : DecoderE e Float
```

Decodes a JSON integer or float as a float.

## `bool`

```
bool : DecoderE e Bool
```

Decodes a JSON boolean.

## `nullable`

```
nullable : DecoderE e a -> DecoderE e (Option a)
nullable decoder
```

Succeeds on null or decodes a non-null value.

## `field`

```
field : String -> DecoderE e a -> DecoderE e a
field key decoder
```

Decodes a required field of an object.

## `optionalField`

```
optionalField : String -> DecoderE e a -> DecoderE e (Option a)
optionalField key decoder
```

Decodes an optional object field. A present null is decoded normally.

## `index`

```
index : Int -> DecoderE e a -> DecoderE e a
index i decoder
```

Decodes an element at a zero-based array index.

## `list`

```
list : DecoderE e a -> DecoderE e (List a)
list decoder
```

Decodes each element of a JSON array, in order.

## `members`

```
members : DecoderE e a -> DecoderE e (List (String, a))
members decoder
```

Decodes each member of a JSON object, in stored order, as its key and its
decoded value.

```medaka
> decode (members int) (JObject [|("a", JInt 1), ("b", JInt 2)|])
Ok [("a", 1), ("b", 2)]
```

## `oneOf`

```
oneOf : List (DecoderE e a) -> DecoderE e a
oneOf choices
```

Tries each decoder until one succeeds. If all fail, returns the first error.

## `failWith`

```
failWith : String -> DecoderE e a
failWith message
```

Returns a decoder that fails with a custom message at the current path.

## Instances

### `Display DecodeError`

```
impl Display DecodeError
```

The location and reason of a failed decode, as `errorMessage` renders them.

