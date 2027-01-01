# term.style

Text with colors and attributes such as bold, for a terminal.

Import it in either form:

```
import term.style          -- Style.paint
import term.style.{paint}  -- paint
```

A `Style` is a set of attributes. The styles here combine with `++`, and
`paint` puts one on a piece of text:

```medaka
import term.style.{Color(..), bold, color, paint}

heading : Bool -> String -> String
heading on text = paint on (bold ++ color Cyan) text
```

A terminal reads color from escapes, short runs of characters that begin
with the escape character and are not shown. In a file or a pipe they are
only noise, so `paint` takes a `Bool` that leaves them out. The module
`term` has the usual answer to pass, `term.colorEnabled`. Nothing here has
an effect.

## Styles

### `Color`

```
data Color
  = Black
  | Red
  | Green
  | Yellow
  | Blue
  | Magenta
  | Cyan
  | White
  | BrightBlack
  | BrightRed
  | BrightGreen
  | BrightYellow
  | BrightBlue
  | BrightMagenta
  | BrightCyan
  | BrightWhite
```

One of the sixteen colors that every color terminal has.

The terminal's settings decide the exact shades. `BrightBlack` is a
gray.

Instances: `Eq`, `Debug`

[Source of `Color`](../../stdlib/term/style.mdk#L27)

### `Style`

```
data Style  -- abstract: the constructors are not exported
```

A set of text attributes.

`a ++ b` has the attributes of both. Where both have a text color, or both
have a background color, the one on the right wins. `empty` has no
attributes.

Instances: `Eq`, `Debug`, `Semigroup`, `Monoid`

[Source of `Style`](../../stdlib/term/style.mdk#L51)

### `bold`

```
bold : Style
```

Bold text, which some terminals show as brighter text.

Styles combine with `++`:

```medaka
> paint True (bold ++ color Red) "failed"
"\u{1b}[1;31mfailed\u{1b}[22m\u{1b}[39m"
```

[Source of `bold`](../../stdlib/term/style.mdk#L92)

### `dim`

```
dim : Style
```

Fainter text.

[Source of `dim`](../../stdlib/term/style.mdk#L97)

### `italic`

```
italic : Style
```

Italic text, on a terminal whose font has it.

[Source of `italic`](../../stdlib/term/style.mdk#L102)

### `underline`

```
underline : Style
```

Underlined text.

[Source of `underline`](../../stdlib/term/style.mdk#L107)

### `inverse`

```
inverse : Style
```

Text with the colors of the text and the background swapped.

[Source of `inverse`](../../stdlib/term/style.mdk#L112)

### `color`

```
color : Color -> Style
color c
```

Types: [`Color`](#color)

Text in the color `c`.

[Source of `color`](../../stdlib/term/style.mdk#L117)

### `background`

```
background : Color -> Style
background c
```

Types: [`Color`](#color)

Text on a background of the color `c`.

[Source of `background`](../../stdlib/term/style.mdk#L122)

## Painting

### `paint`

```
paint : Bool -> Style -> String -> String
paint on style text
```

The text with the style turned on before it and off after it.

The text is returned unchanged when `on` is `False`, when the style is
`empty` and when the text is empty.

Painted text can be part of a longer text that is painted in turn. After
the inner part, the outer style continues.

```medaka
> paint True (color Green) "ok"
"\u{1b}[32mok\u{1b}[39m"
> paint False (color Green) "ok"
"ok"
```

[Source of `paint`](../../stdlib/term/style.mdk#L140)

