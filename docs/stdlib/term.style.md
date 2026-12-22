# term.style

Text with colors and attributes such as bold, for a terminal.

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

### `Style`

```
data Style  -- abstract: the constructors are not exported
```

A set of text attributes.

`a ++ b` has the attributes of both. Where both have a text color, or both
have a background color, the one on the right wins. `empty` has no
attributes.

Instances: `Eq`, `Debug`, `Semigroup`, `Monoid`

### `bold`

```
bold : Style
```

Bold text, which some terminals show as brighter text.

### `dim`

```
dim : Style
```

Fainter text.

### `italic`

```
italic : Style
```

Italic text, on a terminal whose font has it.

### `underline`

```
underline : Style
```

Underlined text.

### `inverse`

```
inverse : Style
```

Text with the colors of the text and the background swapped.

### `color`

```
color : Color -> Style
color c
```

Text in the color `c`.

### `background`

```
background : Color -> Style
background c
```

Text on a background of the color `c`.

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

