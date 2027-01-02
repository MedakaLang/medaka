# META
source_lines=203
stages=DESUGAR,MARK
# SOURCE
{- | Text with colors and attributes such as bold, for a terminal.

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
   an effect. -}

import string as Str

-- # Styles

{- | One of the sixteen colors that every color terminal has.

   The terminal's settings decide the exact shades. `BrightBlack` is a
   gray. -}
public export data Color =
  | Black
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
  deriving (Eq, Debug)

{- | A set of text attributes.

   `a ++ b` has the attributes of both. Where both have a text color, or both
   have a background color, the one on the right wins. `empty` has no
   attributes. -}
export data Style = Style {
  bold : Bool,
  dim : Bool,
  italic : Bool,
  underline : Bool,
  inverse : Bool,
  textColor : Option Color,
  backgroundColor : Option Color,
} deriving (Eq, Debug)

export impl Semigroup Style where
  append a b = Style {
    bold = a.bold || b.bold,
    dim = a.dim || b.dim,
    italic = a.italic || b.italic,
    underline = a.underline || b.underline,
    inverse = a.inverse || b.inverse,
    textColor = orElse b.textColor a.textColor,
    backgroundColor = orElse b.backgroundColor a.backgroundColor,
  }

export impl Monoid Style where
  empty = plain

plain : Style
plain = Style {
  bold = False,
  dim = False,
  italic = False,
  underline = False,
  inverse = False,
  textColor = None,
  backgroundColor = None,
}

{- | Bold text, which some terminals show as brighter text.

   Styles combine with `++`:

   > paint True (bold ++ color Red) "failed"
   "\u{1b}[1;31mfailed\u{1b}[22m\u{1b}[39m" -}
export
bold : Style
bold = { plain | bold = True }

{- | Fainter text. -}
export
dim : Style
dim = { plain | dim = True }

{- | Italic text, on a terminal whose font has it. -}
export
italic : Style
italic = { plain | italic = True }

{- | Underlined text. -}
export
underline : Style
underline = { plain | underline = True }

{- | Text with the colors of the text and the background swapped. -}
export
inverse : Style
inverse = { plain | inverse = True }

{- | Text in the color `c`. -}
export
color : Color -> Style
color c = { plain | textColor = Some c }

{- | Text on a background of the color `c`. -}
export
background : Color -> Style
background c = { plain | backgroundColor = Some c }

-- # Painting

{- | The text with the style turned on before it and off after it.

   The text is returned unchanged when `on` is `False`, when the style is
   `empty` and when the text is empty.

   Painted text can be part of a longer text that is painted in turn. After
   the inner part, the outer style continues.

   > paint True (color Green) "ok"
   "\u{1b}[32mok\u{1b}[39m"
   > paint False (color Green) "ok"
   "ok" -}
export
paint : Bool -> Style -> String -> String
paint on style text =
  if on && text /= "" then paintGroups (attributeGroups style) text else text

-- Attributes that one code turns off together, and the codes that turn each
-- of them on. The codes are those of the SGR escape (ECMA-48, 8.3.117).
data Group = Group { on : List Int, off : Int }

attributeGroups : Style -> List Group
attributeGroups style =
  filter
    (group => not (isEmpty group.on))
    [
      Group { on = codeWhen style.bold 1 ++ codeWhen style.dim 2, off = 22 },
      Group { on = codeWhen style.italic 3, off = 23 },
      Group { on = codeWhen style.underline 4, off = 24 },
      Group { on = codeWhen style.inverse 7, off = 27 },
      Group { on = toList (map textCode style.textColor), off = 39 },
      Group { on = toList (map backgroundCode style.backgroundColor), off = 49 },
    ]

codeWhen : Bool -> Int -> List Int
codeWhen present code = if present then [code] else []

paintGroups : List Group -> String -> String
paintGroups [] text = text
paintGroups groups text =
  let start = escape (flatMap (group => group.on) groups)
  let end = stringConcat (map (group => escape [group.off]) groups)
  "\{start}\{fold resumeGroup text groups}\{end}"

-- The text with the group turned on again wherever painted text inside it
-- turns the group off. This is why `paintGroups` turns each group off with an
-- escape of its own: one escape holding several off codes would not be found.
resumeGroup : String -> Group -> String
resumeGroup text group =
  let off = escape [group.off]
  Str.replaceAll off (off ++ escape group.on) text

escape : List Int -> String
escape codes = "\u{1b}[\{Str.join ";" (map intToString codes)}m"

textCode : Color -> Int
textCode Black = 30
textCode Red = 31
textCode Green = 32
textCode Yellow = 33
textCode Blue = 34
textCode Magenta = 35
textCode Cyan = 36
textCode White = 37
textCode BrightBlack = 90
textCode BrightRed = 91
textCode BrightGreen = 92
textCode BrightYellow = 93
textCode BrightBlue = 94
textCode BrightMagenta = 95
textCode BrightCyan = 96
textCode BrightWhite = 97

-- A background code is the text code of the same color plus 10.
backgroundCode : Color -> Int
backgroundCode c = textCode c + 10
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("string") "Str"))
(DData Public "Color" () ((variant "Black" (ConPos)) (variant "Red" (ConPos)) (variant "Green" (ConPos)) (variant "Yellow" (ConPos)) (variant "Blue" (ConPos)) (variant "Magenta" (ConPos)) (variant "Cyan" (ConPos)) (variant "White" (ConPos)) (variant "BrightBlack" (ConPos)) (variant "BrightRed" (ConPos)) (variant "BrightGreen" (ConPos)) (variant "BrightYellow" (ConPos)) (variant "BrightBlue" (ConPos)) (variant "BrightMagenta" (ConPos)) (variant "BrightCyan" (ConPos)) (variant "BrightWhite" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Color")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Black") (PCon "Black")) () (EVar "True")) (arm (PTuple (PCon "Red") (PCon "Red")) () (EVar "True")) (arm (PTuple (PCon "Green") (PCon "Green")) () (EVar "True")) (arm (PTuple (PCon "Yellow") (PCon "Yellow")) () (EVar "True")) (arm (PTuple (PCon "Blue") (PCon "Blue")) () (EVar "True")) (arm (PTuple (PCon "Magenta") (PCon "Magenta")) () (EVar "True")) (arm (PTuple (PCon "Cyan") (PCon "Cyan")) () (EVar "True")) (arm (PTuple (PCon "White") (PCon "White")) () (EVar "True")) (arm (PTuple (PCon "BrightBlack") (PCon "BrightBlack")) () (EVar "True")) (arm (PTuple (PCon "BrightRed") (PCon "BrightRed")) () (EVar "True")) (arm (PTuple (PCon "BrightGreen") (PCon "BrightGreen")) () (EVar "True")) (arm (PTuple (PCon "BrightYellow") (PCon "BrightYellow")) () (EVar "True")) (arm (PTuple (PCon "BrightBlue") (PCon "BrightBlue")) () (EVar "True")) (arm (PTuple (PCon "BrightMagenta") (PCon "BrightMagenta")) () (EVar "True")) (arm (PTuple (PCon "BrightCyan") (PCon "BrightCyan")) () (EVar "True")) (arm (PTuple (PCon "BrightWhite") (PCon "BrightWhite")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Color")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Black") () (ELit (LString "Black"))) (arm (PCon "Red") () (ELit (LString "Red"))) (arm (PCon "Green") () (ELit (LString "Green"))) (arm (PCon "Yellow") () (ELit (LString "Yellow"))) (arm (PCon "Blue") () (ELit (LString "Blue"))) (arm (PCon "Magenta") () (ELit (LString "Magenta"))) (arm (PCon "Cyan") () (ELit (LString "Cyan"))) (arm (PCon "White") () (ELit (LString "White"))) (arm (PCon "BrightBlack") () (ELit (LString "BrightBlack"))) (arm (PCon "BrightRed") () (ELit (LString "BrightRed"))) (arm (PCon "BrightGreen") () (ELit (LString "BrightGreen"))) (arm (PCon "BrightYellow") () (ELit (LString "BrightYellow"))) (arm (PCon "BrightBlue") () (ELit (LString "BrightBlue"))) (arm (PCon "BrightMagenta") () (ELit (LString "BrightMagenta"))) (arm (PCon "BrightCyan") () (ELit (LString "BrightCyan"))) (arm (PCon "BrightWhite") () (ELit (LString "BrightWhite")))))))
(DData Abstract "Style" () ((variant "Style" (ConNamed (field "bold" (TyCon "Bool")) (field "dim" (TyCon "Bool")) (field "italic" (TyCon "Bool")) (field "underline" (TyCon "Bool")) (field "inverse" (TyCon "Bool")) (field "textColor" (TyApp (TyCon "Option") (TyCon "Color"))) (field "backgroundColor" (TyApp (TyCon "Option") (TyCon "Color")))))) ())
(DImpl true "Eq" ((TyCon "Style")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Style" ((rf "bold" (PVar "$der$a0")) (rf "dim" (PVar "$der$a1")) (rf "italic" (PVar "$der$a2")) (rf "underline" (PVar "$der$a3")) (rf "inverse" (PVar "$der$a4")) (rf "textColor" (PVar "$der$a5")) (rf "backgroundColor" (PVar "$der$a6"))) false) (PRec "Style" ((rf "bold" (PVar "$der$b0")) (rf "dim" (PVar "$der$b1")) (rf "italic" (PVar "$der$b2")) (rf "underline" (PVar "$der$b3")) (rf "inverse" (PVar "$der$b4")) (rf "textColor" (PVar "$der$b5")) (rf "backgroundColor" (PVar "$der$b6"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))))))))
(DImpl true "Debug" ((TyCon "Style")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Style" ((rf "bold" (PVar "$der$a0")) (rf "dim" (PVar "$der$a1")) (rf "italic" (PVar "$der$a2")) (rf "underline" (PVar "$der$a3")) (rf "inverse" (PVar "$der$a4")) (rf "textColor" (PVar "$der$a5")) (rf "backgroundColor" (PVar "$der$a6"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Style {")) (ELit (LString " bold = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", dim = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", italic = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", underline = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", inverse = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", textColor = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", backgroundColor = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString " }"))))))))
(DImpl true "Semigroup" ((TyCon "Style")) () ((im "append" ((PVar "a") (PVar "b")) (ERecordCreate "Style" ((fa "bold" (EBinOp "||" (EFieldAccess (EVar "a") "bold") (EFieldAccess (EVar "b") "bold"))) (fa "dim" (EBinOp "||" (EFieldAccess (EVar "a") "dim") (EFieldAccess (EVar "b") "dim"))) (fa "italic" (EBinOp "||" (EFieldAccess (EVar "a") "italic") (EFieldAccess (EVar "b") "italic"))) (fa "underline" (EBinOp "||" (EFieldAccess (EVar "a") "underline") (EFieldAccess (EVar "b") "underline"))) (fa "inverse" (EBinOp "||" (EFieldAccess (EVar "a") "inverse") (EFieldAccess (EVar "b") "inverse"))) (fa "textColor" (EApp (EApp (EVar "orElse") (EFieldAccess (EVar "b") "textColor")) (EFieldAccess (EVar "a") "textColor"))) (fa "backgroundColor" (EApp (EApp (EVar "orElse") (EFieldAccess (EVar "b") "backgroundColor")) (EFieldAccess (EVar "a") "backgroundColor"))))))))
(DImpl true "Monoid" ((TyCon "Style")) () ((im "empty" () (EVar "plain"))))
(DTypeSig false "plain" (TyCon "Style"))
(DFunDef false "plain" () (ERecordCreate "Style" ((fa "bold" (EVar "False")) (fa "dim" (EVar "False")) (fa "italic" (EVar "False")) (fa "underline" (EVar "False")) (fa "inverse" (EVar "False")) (fa "textColor" (EVar "None")) (fa "backgroundColor" (EVar "None")))))
(DTypeSig true "bold" (TyCon "Style"))
(DFunDef false "bold" () (ERecordUpdate (EVar "plain") ((fa "bold" (EVar "True")))))
(DTypeSig true "dim" (TyCon "Style"))
(DFunDef false "dim" () (ERecordUpdate (EVar "plain") ((fa "dim" (EVar "True")))))
(DTypeSig true "italic" (TyCon "Style"))
(DFunDef false "italic" () (ERecordUpdate (EVar "plain") ((fa "italic" (EVar "True")))))
(DTypeSig true "underline" (TyCon "Style"))
(DFunDef false "underline" () (ERecordUpdate (EVar "plain") ((fa "underline" (EVar "True")))))
(DTypeSig true "inverse" (TyCon "Style"))
(DFunDef false "inverse" () (ERecordUpdate (EVar "plain") ((fa "inverse" (EVar "True")))))
(DTypeSig true "color" (TyFun (TyCon "Color") (TyCon "Style")))
(DFunDef false "color" ((PVar "c")) (ERecordUpdate (EVar "plain") ((fa "textColor" (EApp (EVar "Some") (EVar "c"))))))
(DTypeSig true "background" (TyFun (TyCon "Color") (TyCon "Style")))
(DFunDef false "background" ((PVar "c")) (ERecordUpdate (EVar "plain") ((fa "backgroundColor" (EApp (EVar "Some") (EVar "c"))))))
(DTypeSig true "paint" (TyFun (TyCon "Bool") (TyFun (TyCon "Style") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "paint" ((PVar "on") (PVar "style") (PVar "text")) (EIf (EBinOp "&&" (EVar "on") (EBinOp "/=" (EVar "text") (ELit (LString "")))) (EApp (EApp (EVar "paintGroups") (EApp (EVar "attributeGroups") (EVar "style"))) (EVar "text")) (EVar "text")))
(DData Private "Group" () ((variant "Group" (ConNamed (field "on" (TyApp (TyCon "List") (TyCon "Int"))) (field "off" (TyCon "Int"))))) ())
(DTypeSig false "attributeGroups" (TyFun (TyCon "Style") (TyApp (TyCon "List") (TyCon "Group"))))
(DFunDef false "attributeGroups" ((PVar "style")) (EApp (EApp (EVar "filter") (ELam ((PVar "group")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "group") "on"))))) (EListLit (ERecordCreate "Group" ((fa "on" (EBinOp "++" (EApp (EApp (EVar "codeWhen") (EFieldAccess (EVar "style") "bold")) (ELit (LInt 1))) (EApp (EApp (EVar "codeWhen") (EFieldAccess (EVar "style") "dim")) (ELit (LInt 2))))) (fa "off" (ELit (LInt 22))))) (ERecordCreate "Group" ((fa "on" (EApp (EApp (EVar "codeWhen") (EFieldAccess (EVar "style") "italic")) (ELit (LInt 3)))) (fa "off" (ELit (LInt 23))))) (ERecordCreate "Group" ((fa "on" (EApp (EApp (EVar "codeWhen") (EFieldAccess (EVar "style") "underline")) (ELit (LInt 4)))) (fa "off" (ELit (LInt 24))))) (ERecordCreate "Group" ((fa "on" (EApp (EApp (EVar "codeWhen") (EFieldAccess (EVar "style") "inverse")) (ELit (LInt 7)))) (fa "off" (ELit (LInt 27))))) (ERecordCreate "Group" ((fa "on" (EApp (EVar "toList") (EApp (EApp (EVar "map") (EVar "textCode")) (EFieldAccess (EVar "style") "textColor")))) (fa "off" (ELit (LInt 39))))) (ERecordCreate "Group" ((fa "on" (EApp (EVar "toList") (EApp (EApp (EVar "map") (EVar "backgroundCode")) (EFieldAccess (EVar "style") "backgroundColor")))) (fa "off" (ELit (LInt 49))))))))
(DTypeSig false "codeWhen" (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "codeWhen" ((PVar "present") (PVar "code")) (EIf (EVar "present") (EListLit (EVar "code")) (EListLit)))
(DTypeSig false "paintGroups" (TyFun (TyApp (TyCon "List") (TyCon "Group")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "paintGroups" ((PList) (PVar "text")) (EVar "text"))
(DFunDef false "paintGroups" ((PVar "groups") (PVar "text")) (EBlock (DoLet false false (PVar "start") (EApp (EVar "escape") (EApp (EApp (EVar "flatMap") (ELam ((PVar "group")) (EFieldAccess (EVar "group") "on"))) (EVar "groups")))) (DoLet false false (PVar "end") (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (ELam ((PVar "group")) (EApp (EVar "escape") (EListLit (EFieldAccess (EVar "group") "off"))))) (EVar "groups")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "start"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "fold") (EVar "resumeGroup")) (EVar "text")) (EVar "groups")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "end"))) (ELit (LString ""))))))
(DTypeSig false "resumeGroup" (TyFun (TyCon "String") (TyFun (TyCon "Group") (TyCon "String"))))
(DFunDef false "resumeGroup" ((PVar "text") (PVar "group")) (EBlock (DoLet false false (PVar "off") (EApp (EVar "escape") (EListLit (EFieldAccess (EVar "group") "off")))) (DoExpr (EApp (EApp (EApp (EVar "Str.replaceAll") (EVar "off")) (EBinOp "++" (EVar "off") (EApp (EVar "escape") (EFieldAccess (EVar "group") "on")))) (EVar "text")))))
(DTypeSig false "escape" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "escape" ((PVar "codes")) (EBinOp "++" (EBinOp "++" (ELit (LString "\u{1b}[")) (EApp (EVar "$core.display") (EApp (EApp (EVar "Str.join") (ELit (LString ";"))) (EApp (EApp (EVar "map") (EVar "intToString")) (EVar "codes"))))) (ELit (LString "m"))))
(DTypeSig false "textCode" (TyFun (TyCon "Color") (TyCon "Int")))
(DFunDef false "textCode" ((PCon "Black")) (ELit (LInt 30)))
(DFunDef false "textCode" ((PCon "Red")) (ELit (LInt 31)))
(DFunDef false "textCode" ((PCon "Green")) (ELit (LInt 32)))
(DFunDef false "textCode" ((PCon "Yellow")) (ELit (LInt 33)))
(DFunDef false "textCode" ((PCon "Blue")) (ELit (LInt 34)))
(DFunDef false "textCode" ((PCon "Magenta")) (ELit (LInt 35)))
(DFunDef false "textCode" ((PCon "Cyan")) (ELit (LInt 36)))
(DFunDef false "textCode" ((PCon "White")) (ELit (LInt 37)))
(DFunDef false "textCode" ((PCon "BrightBlack")) (ELit (LInt 90)))
(DFunDef false "textCode" ((PCon "BrightRed")) (ELit (LInt 91)))
(DFunDef false "textCode" ((PCon "BrightGreen")) (ELit (LInt 92)))
(DFunDef false "textCode" ((PCon "BrightYellow")) (ELit (LInt 93)))
(DFunDef false "textCode" ((PCon "BrightBlue")) (ELit (LInt 94)))
(DFunDef false "textCode" ((PCon "BrightMagenta")) (ELit (LInt 95)))
(DFunDef false "textCode" ((PCon "BrightCyan")) (ELit (LInt 96)))
(DFunDef false "textCode" ((PCon "BrightWhite")) (ELit (LInt 97)))
(DTypeSig false "backgroundCode" (TyFun (TyCon "Color") (TyCon "Int")))
(DFunDef false "backgroundCode" ((PVar "c")) (EBinOp "+" (EApp (EVar "textCode") (EVar "c")) (ELit (LInt 10))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("string") "Str"))
(DData Public "Color" () ((variant "Black" (ConPos)) (variant "Red" (ConPos)) (variant "Green" (ConPos)) (variant "Yellow" (ConPos)) (variant "Blue" (ConPos)) (variant "Magenta" (ConPos)) (variant "Cyan" (ConPos)) (variant "White" (ConPos)) (variant "BrightBlack" (ConPos)) (variant "BrightRed" (ConPos)) (variant "BrightGreen" (ConPos)) (variant "BrightYellow" (ConPos)) (variant "BrightBlue" (ConPos)) (variant "BrightMagenta" (ConPos)) (variant "BrightCyan" (ConPos)) (variant "BrightWhite" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Color")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Black") (PCon "Black")) () (EVar "True")) (arm (PTuple (PCon "Red") (PCon "Red")) () (EVar "True")) (arm (PTuple (PCon "Green") (PCon "Green")) () (EVar "True")) (arm (PTuple (PCon "Yellow") (PCon "Yellow")) () (EVar "True")) (arm (PTuple (PCon "Blue") (PCon "Blue")) () (EVar "True")) (arm (PTuple (PCon "Magenta") (PCon "Magenta")) () (EVar "True")) (arm (PTuple (PCon "Cyan") (PCon "Cyan")) () (EVar "True")) (arm (PTuple (PCon "White") (PCon "White")) () (EVar "True")) (arm (PTuple (PCon "BrightBlack") (PCon "BrightBlack")) () (EVar "True")) (arm (PTuple (PCon "BrightRed") (PCon "BrightRed")) () (EVar "True")) (arm (PTuple (PCon "BrightGreen") (PCon "BrightGreen")) () (EVar "True")) (arm (PTuple (PCon "BrightYellow") (PCon "BrightYellow")) () (EVar "True")) (arm (PTuple (PCon "BrightBlue") (PCon "BrightBlue")) () (EVar "True")) (arm (PTuple (PCon "BrightMagenta") (PCon "BrightMagenta")) () (EVar "True")) (arm (PTuple (PCon "BrightCyan") (PCon "BrightCyan")) () (EVar "True")) (arm (PTuple (PCon "BrightWhite") (PCon "BrightWhite")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "Color")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Black") () (ELit (LString "Black"))) (arm (PCon "Red") () (ELit (LString "Red"))) (arm (PCon "Green") () (ELit (LString "Green"))) (arm (PCon "Yellow") () (ELit (LString "Yellow"))) (arm (PCon "Blue") () (ELit (LString "Blue"))) (arm (PCon "Magenta") () (ELit (LString "Magenta"))) (arm (PCon "Cyan") () (ELit (LString "Cyan"))) (arm (PCon "White") () (ELit (LString "White"))) (arm (PCon "BrightBlack") () (ELit (LString "BrightBlack"))) (arm (PCon "BrightRed") () (ELit (LString "BrightRed"))) (arm (PCon "BrightGreen") () (ELit (LString "BrightGreen"))) (arm (PCon "BrightYellow") () (ELit (LString "BrightYellow"))) (arm (PCon "BrightBlue") () (ELit (LString "BrightBlue"))) (arm (PCon "BrightMagenta") () (ELit (LString "BrightMagenta"))) (arm (PCon "BrightCyan") () (ELit (LString "BrightCyan"))) (arm (PCon "BrightWhite") () (ELit (LString "BrightWhite")))))))
(DData Abstract "Style" () ((variant "Style" (ConNamed (field "bold" (TyCon "Bool")) (field "dim" (TyCon "Bool")) (field "italic" (TyCon "Bool")) (field "underline" (TyCon "Bool")) (field "inverse" (TyCon "Bool")) (field "textColor" (TyApp (TyCon "Option") (TyCon "Color"))) (field "backgroundColor" (TyApp (TyCon "Option") (TyCon "Color")))))) ())
(DImpl true "Eq" ((TyCon "Style")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Style" ((rf "bold" (PVar "$der$a0")) (rf "dim" (PVar "$der$a1")) (rf "italic" (PVar "$der$a2")) (rf "underline" (PVar "$der$a3")) (rf "inverse" (PVar "$der$a4")) (rf "textColor" (PVar "$der$a5")) (rf "backgroundColor" (PVar "$der$a6"))) false) (PRec "Style" ((rf "bold" (PVar "$der$b0")) (rf "dim" (PVar "$der$b1")) (rf "italic" (PVar "$der$b2")) (rf "underline" (PVar "$der$b3")) (rf "inverse" (PVar "$der$b4")) (rf "textColor" (PVar "$der$b5")) (rf "backgroundColor" (PVar "$der$b6"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))))))))
(DImpl true "Debug" ((TyCon "Style")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Style" ((rf "bold" (PVar "$der$a0")) (rf "dim" (PVar "$der$a1")) (rf "italic" (PVar "$der$a2")) (rf "underline" (PVar "$der$a3")) (rf "inverse" (PVar "$der$a4")) (rf "textColor" (PVar "$der$a5")) (rf "backgroundColor" (PVar "$der$a6"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Style {")) (ELit (LString " bold = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", dim = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", italic = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", underline = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", inverse = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", textColor = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", backgroundColor = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString " }"))))))))
(DImpl true "Semigroup" ((TyCon "Style")) () ((im "append" ((PVar "a") (PVar "b")) (ERecordCreate "Style" ((fa "bold" (EBinOp "||" (EFieldAccess (EVar "a") "bold") (EFieldAccess (EVar "b") "bold"))) (fa "dim" (EBinOp "||" (EFieldAccess (EVar "a") "dim") (EFieldAccess (EVar "b") "dim"))) (fa "italic" (EBinOp "||" (EFieldAccess (EVar "a") "italic") (EFieldAccess (EVar "b") "italic"))) (fa "underline" (EBinOp "||" (EFieldAccess (EVar "a") "underline") (EFieldAccess (EVar "b") "underline"))) (fa "inverse" (EBinOp "||" (EFieldAccess (EVar "a") "inverse") (EFieldAccess (EVar "b") "inverse"))) (fa "textColor" (EApp (EApp (EMethodRef "orElse") (EFieldAccess (EVar "b") "textColor")) (EFieldAccess (EVar "a") "textColor"))) (fa "backgroundColor" (EApp (EApp (EMethodRef "orElse") (EFieldAccess (EVar "b") "backgroundColor")) (EFieldAccess (EVar "a") "backgroundColor"))))))))
(DImpl true "Monoid" ((TyCon "Style")) () ((im "empty" () (EVar "plain"))))
(DTypeSig false "plain" (TyCon "Style"))
(DFunDef false "plain" () (ERecordCreate "Style" ((fa "bold" (EVar "False")) (fa "dim" (EVar "False")) (fa "italic" (EVar "False")) (fa "underline" (EVar "False")) (fa "inverse" (EVar "False")) (fa "textColor" (EVar "None")) (fa "backgroundColor" (EVar "None")))))
(DTypeSig true "bold" (TyCon "Style"))
(DFunDef false "bold" () (ERecordUpdate (EVar "plain") ((fa "bold" (EVar "True")))))
(DTypeSig true "dim" (TyCon "Style"))
(DFunDef false "dim" () (ERecordUpdate (EVar "plain") ((fa "dim" (EVar "True")))))
(DTypeSig true "italic" (TyCon "Style"))
(DFunDef false "italic" () (ERecordUpdate (EVar "plain") ((fa "italic" (EVar "True")))))
(DTypeSig true "underline" (TyCon "Style"))
(DFunDef false "underline" () (ERecordUpdate (EVar "plain") ((fa "underline" (EVar "True")))))
(DTypeSig true "inverse" (TyCon "Style"))
(DFunDef false "inverse" () (ERecordUpdate (EVar "plain") ((fa "inverse" (EVar "True")))))
(DTypeSig true "color" (TyFun (TyCon "Color") (TyCon "Style")))
(DFunDef false "color" ((PVar "c")) (ERecordUpdate (EVar "plain") ((fa "textColor" (EApp (EVar "Some") (EVar "c"))))))
(DTypeSig true "background" (TyFun (TyCon "Color") (TyCon "Style")))
(DFunDef false "background" ((PVar "c")) (ERecordUpdate (EVar "plain") ((fa "backgroundColor" (EApp (EVar "Some") (EVar "c"))))))
(DTypeSig true "paint" (TyFun (TyCon "Bool") (TyFun (TyCon "Style") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "paint" ((PVar "on") (PVar "style") (PVar "text")) (EIf (EBinOp "&&" (EVar "on") (EBinOp "/=" (EVar "text") (ELit (LString "")))) (EApp (EApp (EVar "paintGroups") (EApp (EVar "attributeGroups") (EVar "style"))) (EVar "text")) (EVar "text")))
(DData Private "Group" () ((variant "Group" (ConNamed (field "on" (TyApp (TyCon "List") (TyCon "Int"))) (field "off" (TyCon "Int"))))) ())
(DTypeSig false "attributeGroups" (TyFun (TyCon "Style") (TyApp (TyCon "List") (TyCon "Group"))))
(DFunDef false "attributeGroups" ((PVar "style")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "group")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "group") "on"))))) (EListLit (ERecordCreate "Group" ((fa "on" (EBinOp "++" (EApp (EApp (EVar "codeWhen") (EFieldAccess (EVar "style") "bold")) (ELit (LInt 1))) (EApp (EApp (EVar "codeWhen") (EFieldAccess (EVar "style") "dim")) (ELit (LInt 2))))) (fa "off" (ELit (LInt 22))))) (ERecordCreate "Group" ((fa "on" (EApp (EApp (EVar "codeWhen") (EFieldAccess (EVar "style") "italic")) (ELit (LInt 3)))) (fa "off" (ELit (LInt 23))))) (ERecordCreate "Group" ((fa "on" (EApp (EApp (EVar "codeWhen") (EFieldAccess (EVar "style") "underline")) (ELit (LInt 4)))) (fa "off" (ELit (LInt 24))))) (ERecordCreate "Group" ((fa "on" (EApp (EApp (EVar "codeWhen") (EFieldAccess (EVar "style") "inverse")) (ELit (LInt 7)))) (fa "off" (ELit (LInt 27))))) (ERecordCreate "Group" ((fa "on" (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (EVar "textCode")) (EFieldAccess (EVar "style") "textColor")))) (fa "off" (ELit (LInt 39))))) (ERecordCreate "Group" ((fa "on" (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (EVar "backgroundCode")) (EFieldAccess (EVar "style") "backgroundColor")))) (fa "off" (ELit (LInt 49))))))))
(DTypeSig false "codeWhen" (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "codeWhen" ((PVar "present") (PVar "code")) (EIf (EVar "present") (EListLit (EVar "code")) (EListLit)))
(DTypeSig false "paintGroups" (TyFun (TyApp (TyCon "List") (TyCon "Group")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "paintGroups" ((PList) (PVar "text")) (EVar "text"))
(DFunDef false "paintGroups" ((PVar "groups") (PVar "text")) (EBlock (DoLet false false (PVar "start") (EApp (EVar "escape") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "group")) (EFieldAccess (EVar "group") "on"))) (EVar "groups")))) (DoLet false false (PVar "end") (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (ELam ((PVar "group")) (EApp (EVar "escape") (EListLit (EFieldAccess (EVar "group") "off"))))) (EVar "groups")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "start"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EMethodRef "fold") (EVar "resumeGroup")) (EVar "text")) (EVar "groups")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "end"))) (ELit (LString ""))))))
(DTypeSig false "resumeGroup" (TyFun (TyCon "String") (TyFun (TyCon "Group") (TyCon "String"))))
(DFunDef false "resumeGroup" ((PVar "text") (PVar "group")) (EBlock (DoLet false false (PVar "off") (EApp (EVar "escape") (EListLit (EFieldAccess (EVar "group") "off")))) (DoExpr (EApp (EApp (EApp (EVar "Str.replaceAll") (EVar "off")) (EBinOp "++" (EVar "off") (EApp (EVar "escape") (EFieldAccess (EVar "group") "on")))) (EVar "text")))))
(DTypeSig false "escape" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "String")))
(DFunDef false "escape" ((PVar "codes")) (EBinOp "++" (EBinOp "++" (ELit (LString "\u{1b}[")) (EApp (EVar "$core.display") (EApp (EApp (EVar "Str.join") (ELit (LString ";"))) (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EVar "codes"))))) (ELit (LString "m"))))
(DTypeSig false "textCode" (TyFun (TyCon "Color") (TyCon "Int")))
(DFunDef false "textCode" ((PCon "Black")) (ELit (LInt 30)))
(DFunDef false "textCode" ((PCon "Red")) (ELit (LInt 31)))
(DFunDef false "textCode" ((PCon "Green")) (ELit (LInt 32)))
(DFunDef false "textCode" ((PCon "Yellow")) (ELit (LInt 33)))
(DFunDef false "textCode" ((PCon "Blue")) (ELit (LInt 34)))
(DFunDef false "textCode" ((PCon "Magenta")) (ELit (LInt 35)))
(DFunDef false "textCode" ((PCon "Cyan")) (ELit (LInt 36)))
(DFunDef false "textCode" ((PCon "White")) (ELit (LInt 37)))
(DFunDef false "textCode" ((PCon "BrightBlack")) (ELit (LInt 90)))
(DFunDef false "textCode" ((PCon "BrightRed")) (ELit (LInt 91)))
(DFunDef false "textCode" ((PCon "BrightGreen")) (ELit (LInt 92)))
(DFunDef false "textCode" ((PCon "BrightYellow")) (ELit (LInt 93)))
(DFunDef false "textCode" ((PCon "BrightBlue")) (ELit (LInt 94)))
(DFunDef false "textCode" ((PCon "BrightMagenta")) (ELit (LInt 95)))
(DFunDef false "textCode" ((PCon "BrightCyan")) (ELit (LInt 96)))
(DFunDef false "textCode" ((PCon "BrightWhite")) (ELit (LInt 97)))
(DTypeSig false "backgroundCode" (TyFun (TyCon "Color") (TyCon "Int")))
(DFunDef false "backgroundCode" ((PVar "c")) (EBinOp "+" (EApp (EVar "textCode") (EVar "c")) (ELit (LInt 10))))
