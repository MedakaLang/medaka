# json.encoder

Builders that turn application values into JSON values.

A constructor of `Json` encodes one value. This module encodes the shapes
around it: `nullable` turns an absent value into null, `list` and `array`
encode each element of a sequence, and `fromMap` encodes a `Map` with text
keys as an object.

`object` builds an object from members. A member made by `optionalField`
is left out of the object when its value is `None`, where `nullable`
would write a null:

```medaka
data User = User { name : String, email : Option String, tags : List String }
userJson u = object [
  field "name" (JString u.name),
  optionalField "email" JString u.email,
  field "tags" (list JString u.tags),
]
```

The module `json` turns the result into text.

## `nullable`

```
nullable : (a -> <e> Json) -> Option a -> <e> Json
nullable encode _
```

The JSON value for a value that may be absent: `None` is null.

```medaka
> nullable JInt (Some 3)
3
> nullable JInt None
null
```

## `list`

```
list : (a -> <e> Json) -> List a -> <e> Json
list encode xs
```

A JSON array of the elements of a list, each encoded by the function.

```medaka
> list JString ["a", "b"]
["a","b"]
> list (nullable JInt) [Some 1, None]
[1,null]
```

## `array`

```
array : (a -> <e> Json) -> Array a -> <e> Json
array encode xs
```

A JSON array of the elements of an array, each encoded by the function.

```medaka
> array JInt (arrayFromList [1, 2, 3])
[1,2,3]
```

## `fromMap`

```
fromMap : (v -> <e> Json) -> Map String v -> <e> Json
fromMap encode m
```

A JSON object with one member for each key of a map, in the order of
the keys.

```medaka
> fromMap JInt (Map.fromList [("b", 2), ("a", 1)])
{"a":1,"b":2}
```

## `Member`

```
data Member  -- abstract: the constructors are not exported
```

One member of an object under construction, which may be left out.

`field` makes a member that is always written and `optionalField` one
that is written only when it has a value. `object` puts members
together.

Instances: `Eq`, `Debug`

## `field`

```
field : String -> Json -> Member
field key value
```

A member that is always written.

```medaka
> object [field "id" (JInt 7), field "name" (JString "Ada")]
{"id":7,"name":"Ada"}
```

## `optionalField`

```
optionalField : String -> (a -> <e> Json) -> Option a -> <e> Member
optionalField key encode _
```

A member that is written when the value is `Some` and left out when it
is `None`.

To write a null for an absent value, use `field` with `nullable`.

```medaka
> object [optionalField "note" JString (Some "hi")]
{"note":"hi"}
> object [optionalField "note" JString None]
{}
```

## `object`

```
object : List Member -> Json
object members
```

A JSON object of the members that are written, in the order given.

A key given twice is written twice.

```medaka
> object [field "id" (JInt 7), optionalField "note" JString None, field "ok" (JBool True)]
{"id":7,"ok":true}
```

