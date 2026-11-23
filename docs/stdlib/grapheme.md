# grapheme

Unicode extended grapheme clusters.

A grapheme is a user-perceived character, which can contain several
Unicode codepoints. Segmentation follows Unicode 17.0.0 UAX #29.

`boundaries` returns codepoint offsets, including the start and end of
the string. `split` returns the text of each grapheme. All four
operations take O(n) time in the number of codepoints. `count` handles
ASCII directly and otherwise decodes the input into an array of
codepoints. `fold`, `boundaries`, and `split` each decode the input into
an array. `count` allocates no list of clusters, while `fold` constructs
one string per cluster.

## `count`

```
count : String -> Int
count text
```

The number of extended grapheme clusters in a string.

```medaka
> count "á🇺🇸"
2
```

## `boundaries`

```
boundaries : String -> List Int
boundaries text
```

Codepoint offsets at every grapheme boundary, including both endpoints.

The empty string has one boundary, at offset zero.

```medaka
> boundaries "áb"
[0, 2, 3]
```

## `fold`

```
fold : (a -> String -> <e> a) -> a -> String -> <e> a
fold step initial text
```

Folds over extended grapheme clusters in order.

```medaka
> fold (acc part => acc ++ "[" ++ part ++ "]") "" "áb"
"[á][b]"
```

## `split`

```
split : String -> List String
split text
```

The extended grapheme clusters of a string, in order.

```medaka
> split "áb"
["á", "b"]
```

