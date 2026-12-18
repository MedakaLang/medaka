# grapheme_data

Unicode 17.0.0 grapheme break property tables.

This module stores the Unicode Character Database data used by
grapheme segmentation. The terms for the data are in
stdlib/UNICODE-LICENSE.txt.

## `properties`

```
properties : Int -> Int
properties code
```

The encoded Unicode grapheme properties of a codepoint.

Bits 0 through 3 hold Grapheme_Cluster_Break. Bit 4 is set for
Extended_Pictographic. Bits 5 and 6 hold Indic_Conjunct_Break. Bit 7 is
set when East_Asian_Width is Wide or Fullwidth.

## `graphemeProperty`

```
graphemeProperty : Int -> Int
graphemeProperty code
```

The Unicode Grapheme_Cluster_Break property as an integer.

Other is 0, CR 1, LF 2, Control 3, Extend 4, Regional_Indicator 5,
Prepend 6, SpacingMark 7, L 8, V 9, T 10, LV 11, LVT 12, and ZWJ 13.

## `extendedPictographic`

```
extendedPictographic : Int -> Bool
extendedPictographic code
```

Whether the codepoint has the Unicode Extended_Pictographic property.

## `conjunctProperty`

```
conjunctProperty : Int -> Int
conjunctProperty code
```

The Unicode Indic_Conjunct_Break property as an integer.

None is 0, Consonant is 1, Extend is 2, and Linker is 3.

## `eastAsianWide`

```
eastAsianWide : Int -> Bool
eastAsianWide code
```

Whether the codepoint's East_Asian_Width is Wide or Fullwidth.

