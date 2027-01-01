# grapheme

Unicode extended grapheme clusters.

Import it in either form:

```
import grapheme               -- Grapheme.boundaries
import grapheme.{boundaries}  -- boundaries
```

A grapheme is a user-perceived character, which can contain several
Unicode codepoints. Segmentation follows Unicode 17.0.0 UAX #29.

`boundaries` returns codepoint offsets, including the start and end of
the string. `split` returns all clusters as a list. `toSeq`
produces clusters on demand and retains the original string.
Traversing the whole string takes O(n) time in its number of codepoints.
`length` handles
ASCII directly and otherwise decodes the input into an array of
codepoints. `fold`, `boundaries`, and `split` each decode the input into
an array. `length` allocates no list of clusters, while `fold` constructs
one string per cluster.

`width` measures the terminal columns a string takes, and `padLeft` and
`padRight` pad to a number of columns rather than codepoints.

## `length`

```
length : String -> Int
length text
```

The number of extended grapheme clusters in a string.

```medaka
> length "á🇺🇸"
2
```

[Source of `length`](../../stdlib/grapheme.mdk#L156)

## `width`

```
width : String -> Int
width text
```

The number of terminal columns a string takes.

Each grapheme cluster takes the columns of its first character: two when
that character's East Asian Width is Wide or Fullwidth, none for a control
character or a cluster that starts with a combining mark, and one
otherwise. A cluster holding the emoji variation selector U+FE0F, or a
pair of regional indicators (a flag), takes two. Ambiguous characters
take one, and so does the soft hyphen U+00AD, which a terminal draws as
a hyphen. A tab is a control character, so expand tabs first where
they matter.

```medaka
> width "abc"
3
> width "日本"
4
> width "e\u{0301}"
1
> width "co\u{AD}op"
5
> width "🇺🇸 ❤\u{FE0F}"
5
```

[Source of `width`](../../stdlib/grapheme.mdk#L189)

## `padLeft`

```
padLeft : Int -> Char -> String -> String
padLeft n c text
```

The string padded on the left with `c` until it takes `n` columns.

The padding character counts at its own width, and no copy is added that
would pass `n`. Unchanged when it already takes at least `n` columns.

```medaka
> padLeft 6 '.' "日本"
"..日本"
```

[Source of `padLeft`](../../stdlib/grapheme.mdk#L231)

## `padRight`

```
padRight : Int -> Char -> String -> String
padRight n c text
```

The string padded on the right with `c` until it takes `n` columns.

The padding character counts at its own width, and no copy is added that
would pass `n`. Unchanged when it already takes at least `n` columns.

```medaka
> padRight 6 '.' "日本"
"日本.."
```

[Source of `padRight`](../../stdlib/grapheme.mdk#L245)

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

[Source of `boundaries`](../../stdlib/grapheme.mdk#L282)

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

[Source of `fold`](../../stdlib/grapheme.mdk#L294)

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

[Source of `split`](../../stdlib/grapheme.mdk#L314)

## `toSeq`

```
toSeq : String -> Seq.Seq String
toSeq text
```

Types: [`Seq`](seq.md#seq-1)

Produces the extended grapheme clusters of a string on demand.

Each step examines only the next cluster and the first codepoint following
it. The sequence retains the source string and recomputes a step when it is
requested again.

```medaka
> Seq.toList (toSeq "áb")
["á", "b"]
```

[Source of `toSeq`](../../stdlib/grapheme.mdk#L388)

