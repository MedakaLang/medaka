# META
source_lines=227
stages=DESUGAR,MARK
# SOURCE
-- Tests for the styles and escapes in `stdlib/term/style.mdk`.

import string.{contains}
import term.style.{
  Color(..),
  Style,
  background,
  bold,
  color,
  dim,
  inverse,
  italic,
  paint,
  underline,
}
import test.{expectAll, expectEach, expectEqual, expectNotEqual}

-- # Helpers

-- One attribute of a style. A property cannot draw a `Style`, whose type is
-- abstract, so it draws a list of these and builds the style with `styleOf`.
data Attribute =
  | Bold
  | Dim
  | Italic
  | Underline
  | Inverse
  | Text Color
  | Background Color
  deriving (Debug)

styleOf : List Attribute -> Style
styleOf attributes = foldMap attributeStyle attributes

attributeStyle : Attribute -> Style
attributeStyle Bold = bold
attributeStyle Dim = dim
attributeStyle Italic = italic
attributeStyle Underline = underline
attributeStyle Inverse = inverse
attributeStyle (Text c) = color c
attributeStyle (Background c) = background c

-- Every color with the code for text in it and for a background of it.
colorCodes : List (Color, Int, Int)
colorCodes = [
  (Black, 30, 40),
  (Red, 31, 41),
  (Green, 32, 42),
  (Yellow, 33, 43),
  (Blue, 34, 44),
  (Magenta, 35, 45),
  (Cyan, 36, 46),
  (White, 37, 47),
  (BrightBlack, 90, 100),
  (BrightRed, 91, 101),
  (BrightGreen, 92, 102),
  (BrightYellow, 93, 103),
  (BrightBlue, 94, 104),
  (BrightMagenta, 95, 105),
  (BrightCyan, 96, 106),
  (BrightWhite, 97, 107),
]

allAttributes : Style
allAttributes =
  bold
    ++ dim
    ++ italic
    ++ underline
    ++ inverse
    ++ color BrightWhite
    ++ background Blue

-- # Escapes

test "each attribute is turned on by its own code and off by its own code" = expectEach
  [
    ("bold", expectEqual "\u{1b}[1mx\u{1b}[22m" (paint True bold "x")),
    ("dim", expectEqual "\u{1b}[2mx\u{1b}[22m" (paint True dim "x")),
    ("italic", expectEqual "\u{1b}[3mx\u{1b}[23m" (paint True italic "x")),
    (
      "underline",
      expectEqual "\u{1b}[4mx\u{1b}[24m" (paint True underline "x"),
    ),
    ("inverse", expectEqual "\u{1b}[7mx\u{1b}[27m" (paint True inverse "x")),
  ]

test "each color has its text code and its background code" =
  expectEach
    (flatMap
      ((c, text, back) => [
        (
          "color \{debug c}",
          expectEqual
            "\u{1b}[\{intToString text}mx\u{1b}[39m"
            (paint True (color c) "x"),
        ),
        (
          "background \{debug c}",
          expectEqual
            "\u{1b}[\{intToString back}mx\u{1b}[49m"
            (paint True (background c) "x"),
        ),
      ])
      colorCodes)

test "a combined style is one escape before the text and one per off code after it" = expectAll
  [
    expectEqual
      "\u{1b}[1;31merror\u{1b}[22m\u{1b}[39m"
      (paint True (bold ++ color Red) "error"),
    expectEqual
      "\u{1b}[1;2;3;4;7;97;44mx\u{1b}[22m\u{1b}[23m\u{1b}[24m\u{1b}[27m\u{1b}[39m\u{1b}[49m"
      (paint True allAttributes "x"),
  ]

test "text of several lines and scripts is kept as it is between the escapes" =
  expectEqual
    "\u{1b}[4mone\ntwo é 日本\u{1b}[24m"
    (paint True underline "one\ntwo é 日本")

-- # Nothing to paint

test "the text comes back unchanged when there is nothing to turn on" = expectAll
  [
    expectEqual "x" (paint False allAttributes "x"),
    expectEqual "x" (paint True empty "x"),
    expectEqual "" (paint True allAttributes ""),
    expectEqual "" (paint False empty ""),
  ]

prop "painting with color off returns any text" (xs : List Attribute) (text : String) =
  paint False (styleOf xs) text == text

prop "painting with the empty style returns any text" (on : Bool) (text : String) =
  paint on empty text == text

prop "painted text contains the text" (xs : List Attribute) (text : String) =
  contains text (paint True (styleOf xs) text)

-- # Nesting

test "a different attribute inside painted text leaves the outer one on" =
  expectEqual
    "\u{1b}[31ma \u{1b}[1mb\u{1b}[22m c\u{1b}[39m"
    (paint True (color Red) "a \{paint True bold "b"} c")

test "an inner style of the same kind gives way to the outer one again" = expectEach
  [
    (
      "color in color",
      expectEqual
        "\u{1b}[31ma \u{1b}[34mb\u{1b}[39m\u{1b}[31m c\u{1b}[39m"
        (paint True (color Red) "a \{paint True (color Blue) "b"} c"),
    ),
    (
      "dim in bold, which share an off code",
      expectEqual
        "\u{1b}[1ma \u{1b}[2mb\u{1b}[22m\u{1b}[1m c\u{1b}[22m"
        (paint True bold "a \{paint True dim "b"} c"),
    ),
    (
      "a style of two groups in the same two groups",
      expectEqual
        "\u{1b}[1;31ma\u{1b}[1;34mb\u{1b}[22m\u{1b}[1m\u{1b}[39m\u{1b}[31mc\u{1b}[22m\u{1b}[39m"
        (paint
          True
          (bold ++ color Red)
          "a\{paint True (bold ++ color Blue) "b"}c"),
    ),
    (
      "every inner piece",
      expectEqual
        "\u{1b}[31m\u{1b}[34ma\u{1b}[39m\u{1b}[31m-\u{1b}[32mb\u{1b}[39m\u{1b}[31m\u{1b}[39m"
        (paint
          True
          (color Red)
          "\{paint True (color Blue) "a"}-\{paint True (color Green) "b"}"),
    ),
    (
      "three deep",
      expectEqual
        "\u{1b}[31ma\u{1b}[32mb\u{1b}[34mc\u{1b}[39m\u{1b}[31m\u{1b}[32md\u{1b}[39m\u{1b}[31me\u{1b}[39m"
        (paint
          True
          (color Red)
          "a\{paint True (color Green) "b\{paint True (color Blue) "c"}d"}e"),
    ),
  ]

-- # Combining styles

prop "++ on styles is associative" (xs : List Attribute) (ys : List Attribute) (zs : List Attribute) =
  let a = styleOf xs
  let b = styleOf ys
  let c = styleOf zs
  a ++ b ++ c == a ++ (b ++ c)

prop "empty is an identity of ++ on both sides" (xs : List Attribute) =
  let style = styleOf xs
  empty ++ style == style && style ++ empty == style

prop "a style combined with itself is that style" (xs : List Attribute) =
  let style = styleOf xs
  style ++ style == style

prop "the text color of the right style wins and the background stays" (a : Color) (b : Color) (c : Color) =
  color a ++ background b ++ color c == color c ++ background b

prop "the background color of the right style wins and the text color stays" (a : Color) (b : Color) (c : Color) =
  background a ++ color b ++ background c == background c ++ color b

test "a left style keeps its color when the right one has none" =
  expectEqual (color Red ++ bold) (bold ++ color Red)

test "styles made from different attributes differ" =
  let styles =
    [empty, bold, dim, italic, underline, inverse]
      ++ flatMap ((c, _, _) => [color c, background c]) colorCodes
  expectEach
    (map
      (style => (debug style, expectEqual [style] (filter (== style) styles)))
      styles)

test "the order of two colors of the same kind matters" =
  expectNotEqual (color Red ++ color Blue) (color Blue ++ color Red)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "contains" false))))
(DUse false (UseGroup ("term" "style") ((mem "Color" true) (mem "Style" false) (mem "background" false) (mem "bold" false) (mem "color" false) (mem "dim" false) (mem "inverse" false) (mem "italic" false) (mem "paint" false) (mem "underline" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectNotEqual" false))))
(DData Private "Attribute" () ((variant "Bold" (ConPos)) (variant "Dim" (ConPos)) (variant "Italic" (ConPos)) (variant "Underline" (ConPos)) (variant "Inverse" (ConPos)) (variant "Text" (ConPos (TyCon "Color"))) (variant "Background" (ConPos (TyCon "Color")))) ())
(DImpl true "Debug" ((TyCon "Attribute")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Bold") () (ELit (LString "Bold"))) (arm (PCon "Dim") () (ELit (LString "Dim"))) (arm (PCon "Italic") () (ELit (LString "Italic"))) (arm (PCon "Underline") () (ELit (LString "Underline"))) (arm (PCon "Inverse") () (ELit (LString "Inverse"))) (arm (PCon "Text" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Text ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Background" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Background ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "styleOf" (TyFun (TyApp (TyCon "List") (TyCon "Attribute")) (TyCon "Style")))
(DFunDef false "styleOf" ((PVar "attributes")) (EApp (EApp (EVar "foldMap") (EVar "attributeStyle")) (EVar "attributes")))
(DTypeSig false "attributeStyle" (TyFun (TyCon "Attribute") (TyCon "Style")))
(DFunDef false "attributeStyle" ((PCon "Bold")) (EVar "bold"))
(DFunDef false "attributeStyle" ((PCon "Dim")) (EVar "dim"))
(DFunDef false "attributeStyle" ((PCon "Italic")) (EVar "italic"))
(DFunDef false "attributeStyle" ((PCon "Underline")) (EVar "underline"))
(DFunDef false "attributeStyle" ((PCon "Inverse")) (EVar "inverse"))
(DFunDef false "attributeStyle" ((PCon "Text" (PVar "c"))) (EApp (EVar "color") (EVar "c")))
(DFunDef false "attributeStyle" ((PCon "Background" (PVar "c"))) (EApp (EVar "background") (EVar "c")))
(DTypeSig false "colorCodes" (TyApp (TyCon "List") (TyTuple (TyCon "Color") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "colorCodes" () (EListLit (ETuple (EVar "Black") (ELit (LInt 30)) (ELit (LInt 40))) (ETuple (EVar "Red") (ELit (LInt 31)) (ELit (LInt 41))) (ETuple (EVar "Green") (ELit (LInt 32)) (ELit (LInt 42))) (ETuple (EVar "Yellow") (ELit (LInt 33)) (ELit (LInt 43))) (ETuple (EVar "Blue") (ELit (LInt 34)) (ELit (LInt 44))) (ETuple (EVar "Magenta") (ELit (LInt 35)) (ELit (LInt 45))) (ETuple (EVar "Cyan") (ELit (LInt 36)) (ELit (LInt 46))) (ETuple (EVar "White") (ELit (LInt 37)) (ELit (LInt 47))) (ETuple (EVar "BrightBlack") (ELit (LInt 90)) (ELit (LInt 100))) (ETuple (EVar "BrightRed") (ELit (LInt 91)) (ELit (LInt 101))) (ETuple (EVar "BrightGreen") (ELit (LInt 92)) (ELit (LInt 102))) (ETuple (EVar "BrightYellow") (ELit (LInt 93)) (ELit (LInt 103))) (ETuple (EVar "BrightBlue") (ELit (LInt 94)) (ELit (LInt 104))) (ETuple (EVar "BrightMagenta") (ELit (LInt 95)) (ELit (LInt 105))) (ETuple (EVar "BrightCyan") (ELit (LInt 96)) (ELit (LInt 106))) (ETuple (EVar "BrightWhite") (ELit (LInt 97)) (ELit (LInt 107)))))
(DTypeSig false "allAttributes" (TyCon "Style"))
(DFunDef false "allAttributes" () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "bold") (EVar "dim")) (EVar "italic")) (EVar "underline")) (EVar "inverse")) (EApp (EVar "color") (EVar "BrightWhite"))) (EApp (EVar "background") (EVar "Blue"))))
(DTest false "each attribute is turned on by its own code and off by its own code" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "bold")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[1mx\u{1b}[22m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "bold")) (ELit (LString "x"))))) (ETuple (ELit (LString "dim")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[2mx\u{1b}[22m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "dim")) (ELit (LString "x"))))) (ETuple (ELit (LString "italic")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[3mx\u{1b}[23m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "italic")) (ELit (LString "x"))))) (ETuple (ELit (LString "underline")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[4mx\u{1b}[24m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "underline")) (ELit (LString "x"))))) (ETuple (ELit (LString "inverse")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[7mx\u{1b}[27m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "inverse")) (ELit (LString "x"))))))))
(DTest false "each color has its text code and its background code" (EApp (EVar "expectEach") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "c") (PVar "text") (PVar "back"))) (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "color ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "c")))) (ELit (LString ""))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "\u{1b}[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "text")))) (ELit (LString "mx\u{1b}[39m")))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "c"))) (ELit (LString "x"))))) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "background ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "c")))) (ELit (LString ""))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "\u{1b}[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "back")))) (ELit (LString "mx\u{1b}[49m")))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "background") (EVar "c"))) (ELit (LString "x")))))))) (EVar "colorCodes"))))
(DTest false "a combined style is one escape before the text and one per off code after it" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[1;31merror\u{1b}[22m\u{1b}[39m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EBinOp "++" (EVar "bold") (EApp (EVar "color") (EVar "Red")))) (ELit (LString "error")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[1;2;3;4;7;97;44mx\u{1b}[22m\u{1b}[23m\u{1b}[24m\u{1b}[27m\u{1b}[39m\u{1b}[49m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "allAttributes")) (ELit (LString "x")))))))
(DTest false "text of several lines and scripts is kept as it is between the escapes" (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[4mone\ntwo é 日本\u{1b}[24m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "underline")) (ELit (LString "one\ntwo é 日本")))))
(DTest false "the text comes back unchanged when there is nothing to turn on" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "x"))) (EApp (EApp (EApp (EVar "paint") (EVar "False")) (EVar "allAttributes")) (ELit (LString "x")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "x"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "empty")) (ELit (LString "x")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "allAttributes")) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EApp (EVar "paint") (EVar "False")) (EVar "empty")) (ELit (LString "")))))))
(DProp false "painting with color off returns any text" ((pp "xs" (TyApp (TyCon "List") (TyCon "Attribute"))) (pp "text" (TyCon "String"))) (EBinOp "==" (EApp (EApp (EApp (EVar "paint") (EVar "False")) (EApp (EVar "styleOf") (EVar "xs"))) (EVar "text")) (EVar "text")))
(DProp false "painting with the empty style returns any text" ((pp "on" (TyCon "Bool")) (pp "text" (TyCon "String"))) (EBinOp "==" (EApp (EApp (EApp (EVar "paint") (EVar "on")) (EVar "empty")) (EVar "text")) (EVar "text")))
(DProp false "painted text contains the text" ((pp "xs" (TyApp (TyCon "List") (TyCon "Attribute"))) (pp "text" (TyCon "String"))) (EApp (EApp (EVar "contains") (EVar "text")) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "styleOf") (EVar "xs"))) (EVar "text"))))
(DTest false "a different attribute inside painted text leaves the outer one on" (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[31ma \u{1b}[1mb\u{1b}[22m c\u{1b}[39m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "Red"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "bold")) (ELit (LString "b"))))) (ELit (LString " c"))))))
(DTest false "an inner style of the same kind gives way to the outer one again" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "color in color")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[31ma \u{1b}[34mb\u{1b}[39m\u{1b}[31m c\u{1b}[39m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "Red"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "Blue"))) (ELit (LString "b"))))) (ELit (LString " c")))))) (ETuple (ELit (LString "dim in bold, which share an off code")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[1ma \u{1b}[2mb\u{1b}[22m\u{1b}[1m c\u{1b}[22m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "bold")) (EBinOp "++" (EBinOp "++" (ELit (LString "a ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "dim")) (ELit (LString "b"))))) (ELit (LString " c")))))) (ETuple (ELit (LString "a style of two groups in the same two groups")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[1;31ma\u{1b}[1;34mb\u{1b}[22m\u{1b}[1m\u{1b}[39m\u{1b}[31mc\u{1b}[22m\u{1b}[39m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EBinOp "++" (EVar "bold") (EApp (EVar "color") (EVar "Red")))) (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EBinOp "++" (EVar "bold") (EApp (EVar "color") (EVar "Blue")))) (ELit (LString "b"))))) (ELit (LString "c")))))) (ETuple (ELit (LString "every inner piece")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[31m\u{1b}[34ma\u{1b}[39m\u{1b}[31m-\u{1b}[32mb\u{1b}[39m\u{1b}[31m\u{1b}[39m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "Red"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "Blue"))) (ELit (LString "a"))))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "Green"))) (ELit (LString "b"))))) (ELit (LString "")))))) (ETuple (ELit (LString "three deep")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[31ma\u{1b}[32mb\u{1b}[34mc\u{1b}[39m\u{1b}[31m\u{1b}[32md\u{1b}[39m\u{1b}[31me\u{1b}[39m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "Red"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "Green"))) (EBinOp "++" (EBinOp "++" (ELit (LString "b")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "Blue"))) (ELit (LString "c"))))) (ELit (LString "d")))))) (ELit (LString "e")))))))))
(DProp false "++ on styles is associative" ((pp "xs" (TyApp (TyCon "List") (TyCon "Attribute"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Attribute"))) (pp "zs" (TyApp (TyCon "List") (TyCon "Attribute")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "styleOf") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "styleOf") (EVar "ys"))) (DoLet false false (PVar "c") (EApp (EVar "styleOf") (EVar "zs"))) (DoExpr (EBinOp "==" (EBinOp "++" (EBinOp "++" (EVar "a") (EVar "b")) (EVar "c")) (EBinOp "++" (EVar "a") (EBinOp "++" (EVar "b") (EVar "c")))))))
(DProp false "empty is an identity of ++ on both sides" ((pp "xs" (TyApp (TyCon "List") (TyCon "Attribute")))) (EBlock (DoLet false false (PVar "style") (EApp (EVar "styleOf") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EBinOp "++" (EVar "empty") (EVar "style")) (EVar "style")) (EBinOp "==" (EBinOp "++" (EVar "style") (EVar "empty")) (EVar "style"))))))
(DProp false "a style combined with itself is that style" ((pp "xs" (TyApp (TyCon "List") (TyCon "Attribute")))) (EBlock (DoLet false false (PVar "style") (EApp (EVar "styleOf") (EVar "xs"))) (DoExpr (EBinOp "==" (EBinOp "++" (EVar "style") (EVar "style")) (EVar "style")))))
(DProp false "the text color of the right style wins and the background stays" ((pp "a" (TyCon "Color")) (pp "b" (TyCon "Color")) (pp "c" (TyCon "Color"))) (EBinOp "==" (EBinOp "++" (EBinOp "++" (EApp (EVar "color") (EVar "a")) (EApp (EVar "background") (EVar "b"))) (EApp (EVar "color") (EVar "c"))) (EBinOp "++" (EApp (EVar "color") (EVar "c")) (EApp (EVar "background") (EVar "b")))))
(DProp false "the background color of the right style wins and the text color stays" ((pp "a" (TyCon "Color")) (pp "b" (TyCon "Color")) (pp "c" (TyCon "Color"))) (EBinOp "==" (EBinOp "++" (EBinOp "++" (EApp (EVar "background") (EVar "a")) (EApp (EVar "color") (EVar "b"))) (EApp (EVar "background") (EVar "c"))) (EBinOp "++" (EApp (EVar "background") (EVar "c")) (EApp (EVar "color") (EVar "b")))))
(DTest false "a left style keeps its color when the right one has none" (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EApp (EVar "color") (EVar "Red")) (EVar "bold"))) (EBinOp "++" (EVar "bold") (EApp (EVar "color") (EVar "Red")))))
(DTest false "styles made from different attributes differ" (EBlock (DoLet false false (PVar "styles") (EBinOp "++" (EListLit (EVar "empty") (EVar "bold") (EVar "dim") (EVar "italic") (EVar "underline") (EVar "inverse")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "c") PWild PWild)) (EListLit (EApp (EVar "color") (EVar "c")) (EApp (EVar "background") (EVar "c"))))) (EVar "colorCodes")))) (DoExpr (EApp (EVar "expectEach") (EApp (EApp (EVar "map") (ELam ((PVar "style")) (ETuple (EApp (EVar "debug") (EVar "style")) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "style"))) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "style")))) (EVar "styles")))))) (EVar "styles"))))))
(DTest false "the order of two colors of the same kind matters" (EApp (EApp (EVar "expectNotEqual") (EBinOp "++" (EApp (EVar "color") (EVar "Red")) (EApp (EVar "color") (EVar "Blue")))) (EBinOp "++" (EApp (EVar "color") (EVar "Blue")) (EApp (EVar "color") (EVar "Red")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "contains" false))))
(DUse false (UseGroup ("term" "style") ((mem "Color" true) (mem "Style" false) (mem "background" false) (mem "bold" false) (mem "color" false) (mem "dim" false) (mem "inverse" false) (mem "italic" false) (mem "paint" false) (mem "underline" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectNotEqual" false))))
(DData Private "Attribute" () ((variant "Bold" (ConPos)) (variant "Dim" (ConPos)) (variant "Italic" (ConPos)) (variant "Underline" (ConPos)) (variant "Inverse" (ConPos)) (variant "Text" (ConPos (TyCon "Color"))) (variant "Background" (ConPos (TyCon "Color")))) ())
(DImpl true "Debug" ((TyCon "Attribute")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Bold") () (ELit (LString "Bold"))) (arm (PCon "Dim") () (ELit (LString "Dim"))) (arm (PCon "Italic") () (ELit (LString "Italic"))) (arm (PCon "Underline") () (ELit (LString "Underline"))) (arm (PCon "Inverse") () (ELit (LString "Inverse"))) (arm (PCon "Text" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Text ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0"))))) (arm (PCon "Background" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Background ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "styleOf" (TyFun (TyApp (TyCon "List") (TyCon "Attribute")) (TyCon "Style")))
(DFunDef false "styleOf" ((PVar "attributes")) (EApp (EApp (EMethodRef "foldMap") (EVar "attributeStyle")) (EVar "attributes")))
(DTypeSig false "attributeStyle" (TyFun (TyCon "Attribute") (TyCon "Style")))
(DFunDef false "attributeStyle" ((PCon "Bold")) (EVar "bold"))
(DFunDef false "attributeStyle" ((PCon "Dim")) (EVar "dim"))
(DFunDef false "attributeStyle" ((PCon "Italic")) (EVar "italic"))
(DFunDef false "attributeStyle" ((PCon "Underline")) (EVar "underline"))
(DFunDef false "attributeStyle" ((PCon "Inverse")) (EVar "inverse"))
(DFunDef false "attributeStyle" ((PCon "Text" (PVar "c"))) (EApp (EVar "color") (EVar "c")))
(DFunDef false "attributeStyle" ((PCon "Background" (PVar "c"))) (EApp (EVar "background") (EVar "c")))
(DTypeSig false "colorCodes" (TyApp (TyCon "List") (TyTuple (TyCon "Color") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "colorCodes" () (EListLit (ETuple (EVar "Black") (ELit (LInt 30)) (ELit (LInt 40))) (ETuple (EVar "Red") (ELit (LInt 31)) (ELit (LInt 41))) (ETuple (EVar "Green") (ELit (LInt 32)) (ELit (LInt 42))) (ETuple (EVar "Yellow") (ELit (LInt 33)) (ELit (LInt 43))) (ETuple (EVar "Blue") (ELit (LInt 34)) (ELit (LInt 44))) (ETuple (EVar "Magenta") (ELit (LInt 35)) (ELit (LInt 45))) (ETuple (EVar "Cyan") (ELit (LInt 36)) (ELit (LInt 46))) (ETuple (EVar "White") (ELit (LInt 37)) (ELit (LInt 47))) (ETuple (EVar "BrightBlack") (ELit (LInt 90)) (ELit (LInt 100))) (ETuple (EVar "BrightRed") (ELit (LInt 91)) (ELit (LInt 101))) (ETuple (EVar "BrightGreen") (ELit (LInt 92)) (ELit (LInt 102))) (ETuple (EVar "BrightYellow") (ELit (LInt 93)) (ELit (LInt 103))) (ETuple (EVar "BrightBlue") (ELit (LInt 94)) (ELit (LInt 104))) (ETuple (EVar "BrightMagenta") (ELit (LInt 95)) (ELit (LInt 105))) (ETuple (EVar "BrightCyan") (ELit (LInt 96)) (ELit (LInt 106))) (ETuple (EVar "BrightWhite") (ELit (LInt 97)) (ELit (LInt 107)))))
(DTypeSig false "allAttributes" (TyCon "Style"))
(DFunDef false "allAttributes" () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "bold") (EVar "dim")) (EVar "italic")) (EVar "underline")) (EVar "inverse")) (EApp (EVar "color") (EVar "BrightWhite"))) (EApp (EVar "background") (EVar "Blue"))))
(DTest false "each attribute is turned on by its own code and off by its own code" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "bold")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[1mx\u{1b}[22m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "bold")) (ELit (LString "x"))))) (ETuple (ELit (LString "dim")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[2mx\u{1b}[22m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "dim")) (ELit (LString "x"))))) (ETuple (ELit (LString "italic")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[3mx\u{1b}[23m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "italic")) (ELit (LString "x"))))) (ETuple (ELit (LString "underline")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[4mx\u{1b}[24m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "underline")) (ELit (LString "x"))))) (ETuple (ELit (LString "inverse")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[7mx\u{1b}[27m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "inverse")) (ELit (LString "x"))))))))
(DTest false "each color has its text code and its background code" (EApp (EVar "expectEach") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "c") (PVar "text") (PVar "back"))) (EListLit (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "color ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "c")))) (ELit (LString ""))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "\u{1b}[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "text")))) (ELit (LString "mx\u{1b}[39m")))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "c"))) (ELit (LString "x"))))) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "background ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "c")))) (ELit (LString ""))) (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EBinOp "++" (ELit (LString "\u{1b}[")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "back")))) (ELit (LString "mx\u{1b}[49m")))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "background") (EVar "c"))) (ELit (LString "x")))))))) (EVar "colorCodes"))))
(DTest false "a combined style is one escape before the text and one per off code after it" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[1;31merror\u{1b}[22m\u{1b}[39m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EBinOp "++" (EVar "bold") (EApp (EVar "color") (EVar "Red")))) (ELit (LString "error")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[1;2;3;4;7;97;44mx\u{1b}[22m\u{1b}[23m\u{1b}[24m\u{1b}[27m\u{1b}[39m\u{1b}[49m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "allAttributes")) (ELit (LString "x")))))))
(DTest false "text of several lines and scripts is kept as it is between the escapes" (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[4mone\ntwo é 日本\u{1b}[24m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "underline")) (ELit (LString "one\ntwo é 日本")))))
(DTest false "the text comes back unchanged when there is nothing to turn on" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "x"))) (EApp (EApp (EApp (EVar "paint") (EVar "False")) (EVar "allAttributes")) (ELit (LString "x")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "x"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EMethodRef "empty")) (ELit (LString "x")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "allAttributes")) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EApp (EApp (EVar "paint") (EVar "False")) (EMethodRef "empty")) (ELit (LString "")))))))
(DProp false "painting with color off returns any text" ((pp "xs" (TyApp (TyCon "List") (TyCon "Attribute"))) (pp "text" (TyCon "String"))) (EBinOp "==" (EApp (EApp (EApp (EVar "paint") (EVar "False")) (EApp (EVar "styleOf") (EVar "xs"))) (EVar "text")) (EVar "text")))
(DProp false "painting with the empty style returns any text" ((pp "on" (TyCon "Bool")) (pp "text" (TyCon "String"))) (EBinOp "==" (EApp (EApp (EApp (EVar "paint") (EVar "on")) (EMethodRef "empty")) (EVar "text")) (EVar "text")))
(DProp false "painted text contains the text" ((pp "xs" (TyApp (TyCon "List") (TyCon "Attribute"))) (pp "text" (TyCon "String"))) (EApp (EApp (EVar "contains") (EVar "text")) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "styleOf") (EVar "xs"))) (EVar "text"))))
(DTest false "a different attribute inside painted text leaves the outer one on" (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[31ma \u{1b}[1mb\u{1b}[22m c\u{1b}[39m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "Red"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "bold")) (ELit (LString "b"))))) (ELit (LString " c"))))))
(DTest false "an inner style of the same kind gives way to the outer one again" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "color in color")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[31ma \u{1b}[34mb\u{1b}[39m\u{1b}[31m c\u{1b}[39m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "Red"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "Blue"))) (ELit (LString "b"))))) (ELit (LString " c")))))) (ETuple (ELit (LString "dim in bold, which share an off code")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[1ma \u{1b}[2mb\u{1b}[22m\u{1b}[1m c\u{1b}[22m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "bold")) (EBinOp "++" (EBinOp "++" (ELit (LString "a ")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EVar "dim")) (ELit (LString "b"))))) (ELit (LString " c")))))) (ETuple (ELit (LString "a style of two groups in the same two groups")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[1;31ma\u{1b}[1;34mb\u{1b}[22m\u{1b}[1m\u{1b}[39m\u{1b}[31mc\u{1b}[22m\u{1b}[39m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EBinOp "++" (EVar "bold") (EApp (EVar "color") (EVar "Red")))) (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EBinOp "++" (EVar "bold") (EApp (EVar "color") (EVar "Blue")))) (ELit (LString "b"))))) (ELit (LString "c")))))) (ETuple (ELit (LString "every inner piece")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[31m\u{1b}[34ma\u{1b}[39m\u{1b}[31m-\u{1b}[32mb\u{1b}[39m\u{1b}[31m\u{1b}[39m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "Red"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "Blue"))) (ELit (LString "a"))))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "Green"))) (ELit (LString "b"))))) (ELit (LString "")))))) (ETuple (ELit (LString "three deep")) (EApp (EApp (EVar "expectEqual") (ELit (LString "\u{1b}[31ma\u{1b}[32mb\u{1b}[34mc\u{1b}[39m\u{1b}[31m\u{1b}[32md\u{1b}[39m\u{1b}[31me\u{1b}[39m"))) (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "Red"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "Green"))) (EBinOp "++" (EBinOp "++" (ELit (LString "b")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "paint") (EVar "True")) (EApp (EVar "color") (EVar "Blue"))) (ELit (LString "c"))))) (ELit (LString "d")))))) (ELit (LString "e")))))))))
(DProp false "++ on styles is associative" ((pp "xs" (TyApp (TyCon "List") (TyCon "Attribute"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Attribute"))) (pp "zs" (TyApp (TyCon "List") (TyCon "Attribute")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "styleOf") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "styleOf") (EVar "ys"))) (DoLet false false (PVar "c") (EApp (EVar "styleOf") (EVar "zs"))) (DoExpr (EBinOp "==" (EBinOp "++" (EBinOp "++" (EVar "a") (EVar "b")) (EVar "c")) (EBinOp "++" (EVar "a") (EBinOp "++" (EVar "b") (EVar "c")))))))
(DProp false "empty is an identity of ++ on both sides" ((pp "xs" (TyApp (TyCon "List") (TyCon "Attribute")))) (EBlock (DoLet false false (PVar "style") (EApp (EVar "styleOf") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EBinOp "++" (EMethodRef "empty") (EVar "style")) (EVar "style")) (EBinOp "==" (EBinOp "++" (EVar "style") (EMethodRef "empty")) (EVar "style"))))))
(DProp false "a style combined with itself is that style" ((pp "xs" (TyApp (TyCon "List") (TyCon "Attribute")))) (EBlock (DoLet false false (PVar "style") (EApp (EVar "styleOf") (EVar "xs"))) (DoExpr (EBinOp "==" (EBinOp "++" (EVar "style") (EVar "style")) (EVar "style")))))
(DProp false "the text color of the right style wins and the background stays" ((pp "a" (TyCon "Color")) (pp "b" (TyCon "Color")) (pp "c" (TyCon "Color"))) (EBinOp "==" (EBinOp "++" (EBinOp "++" (EApp (EVar "color") (EVar "a")) (EApp (EVar "background") (EVar "b"))) (EApp (EVar "color") (EVar "c"))) (EBinOp "++" (EApp (EVar "color") (EVar "c")) (EApp (EVar "background") (EVar "b")))))
(DProp false "the background color of the right style wins and the text color stays" ((pp "a" (TyCon "Color")) (pp "b" (TyCon "Color")) (pp "c" (TyCon "Color"))) (EBinOp "==" (EBinOp "++" (EBinOp "++" (EApp (EVar "background") (EVar "a")) (EApp (EVar "color") (EVar "b"))) (EApp (EVar "background") (EVar "c"))) (EBinOp "++" (EApp (EVar "background") (EVar "c")) (EApp (EVar "color") (EVar "b")))))
(DTest false "a left style keeps its color when the right one has none" (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EApp (EVar "color") (EVar "Red")) (EVar "bold"))) (EBinOp "++" (EVar "bold") (EApp (EVar "color") (EVar "Red")))))
(DTest false "styles made from different attributes differ" (EBlock (DoLet false false (PVar "styles") (EBinOp "++" (EListLit (EMethodRef "empty") (EVar "bold") (EVar "dim") (EVar "italic") (EVar "underline") (EVar "inverse")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "c") PWild PWild)) (EListLit (EApp (EVar "color") (EVar "c")) (EApp (EVar "background") (EVar "c"))))) (EVar "colorCodes")))) (DoExpr (EApp (EVar "expectEach") (EApp (EApp (EMethodRef "map") (ELam ((PVar "style")) (ETuple (EApp (EMethodRef "debug") (EVar "style")) (EApp (EApp (EVar "expectEqual") (EListLit (EVar "style"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "style")))) (EVar "styles")))))) (EVar "styles"))))))
(DTest false "the order of two colors of the same kind matters" (EApp (EApp (EVar "expectNotEqual") (EBinOp "++" (EApp (EVar "color") (EVar "Red")) (EApp (EVar "color") (EVar "Blue")))) (EBinOp "++" (EApp (EVar "color") (EVar "Blue")) (EApp (EVar "color") (EVar "Red")))))
