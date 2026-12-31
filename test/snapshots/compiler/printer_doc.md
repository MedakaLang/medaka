# META
source_lines=333
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/printer_doc.mdk — documents and their layout: a Wadler/Leijen algebra of
-- texts, breaks and groups, and the engine that fits one in a width.

public export data Doc =
  | Nil
  | Text String
  | Cat Doc Doc
  -- flat: " "   broken: newline + indent
  | Line
  -- flat: ""    broken: newline + indent
  | Softline
  -- always newline + indent
  | Hardline
  -- an EMPTY output line (no indent) — a preserved blank line between two
  -- statements/arms.  Forces the enclosing group broken.
  | BlankLine
  | Nest Int Doc
  | Group Doc
  -- FlatAlt a b: render `a` when the enclosing group is BROKEN, `b` when FLAT.
  -- A break-only trailing comma is `FlatAlt (text ",") Nil`.
  | FlatAlt Doc Doc
  -- Alt a b: render `a` when its FIRST LINE fits from the current column,
  -- otherwise `b`.  Both share their sub-documents; only one is rendered.
  -- This is how an application chooses between hugging its last argument
  -- (`f x (y =>⏎  …)`) and putting every argument on its own line.
  | Alt Doc Doc
  -- AltBelow w a b: render `a` when its first line fits from the current
  -- column, otherwise `b`, as `Alt` does.  It differs in what an enclosing
  -- choice measures: `a` while a line of `w` columns fits one indent step below
  -- the current indentation, and `b` once it does not.  So a separator moves the
  -- text below while `a` can be whole there, and keeps it on its own line, as
  -- `b`, when moving would not help.
  | AltBelow Int Doc Doc
  -- Whole d: `d` on one line, broken group around it or not.  A `d` with a forced
  -- newline never fits, so an `Alt` that needs it whole takes its other form.
  | Whole Doc
  -- Hang sep body: `sep body` on one line when that fits; else `sep` then the
  -- body one indent step below when the body then fits on ONE line; else
  -- `sep body` inline with the body breaking its own interior (so a list or
  -- record keeps its opener on the separator line).
  | Hang String Doc
  -- LineComment text: a trailing `--` comment anchored to the unit it
  -- documents.  Renders inline as `"  " ++ text`.  It ends the output line, so
  -- every enclosing group is forced broken, and a group that PRECEDES it on
  -- the line is measured only up to it.
  | LineComment String
  -- Fill sepFirst items: FILL (wrap-at-width) layout for a sequence.  When the
  -- enclosing group is FLAT it is exactly `sepBy Line items`.  When BROKEN it
  -- packs greedily: each item goes on the current line if it still fits
  -- `defaultWidth`, otherwise it starts a new line at the current indent.
  -- The leading Bool says whether a separator precedes the FIRST item of this
  -- (sub)sequence — the render loop re-pushes the unconsumed tail as
  -- `Fill True rest`.  Items must be BREAK-FREE: they render Flat.
  | Fill Bool (List Doc)

export
text : String -> Doc
text s = Text s

export
group : Doc -> Doc
group d = Group d

-- the break-only trailing comma for a delimited list: `,` when broken, nothing
-- when flat.
export
trailingCommaDoc : Doc
trailingCommaDoc = FlatAlt (text ",") Nil

-- one 2-space indent step
export
nest : Doc -> Doc
nest d = Nest 2 d

export
sepBy : Doc -> List Doc -> Doc
sepBy _ [] = Nil
sepBy _ [x] = x
sepBy sep (x :: xs) = Cat x (Cat sep (sepBy sep xs))

export
concatD : List Doc -> Doc
concatD [] = Nil
concatD (d :: ds) = Cat d (concatD ds)

-- A forced newline then the content indented one step (match/do/where/record/
-- interface/impl bodies).
export
indentBlock : Doc -> Doc
indentBlock d = Nest 2 (Cat Hardline d)

-- How the breaks of a group are rendered.
data Mode = Flat | Broken

-- What is left to render: an indent, a mode and a document.
data Item = Item Int Mode Doc

defaultWidth : Int
defaultWidth = 80

-- The FLAT expansion of a `Fill` — items separated by a single `Line` (a space
-- in Flat mode), with a leading separator iff the leading Bool is True.
fillFlatDoc : Bool -> List Doc -> Doc
fillFlatDoc _ [] = Nil
fillFlatDoc False ds = sepBy Line ds
fillFlatDoc True ds = Cat Line (sepBy Line ds)

export
hangInline : String -> Doc -> Doc
hangInline sep d = Cat (text sep) (Cat (text " ") d)

-- `d` with every breakable point taken flat, so the layout never moves text
-- off the line it starts on (hard newlines stay).
export
flatDoc : Doc -> Doc
flatDoc (Cat a b) = Cat (flatDoc a) (flatDoc b)
flatDoc (Nest j d) = Nest j (flatDoc d)
flatDoc (Group d) = flatDoc d
flatDoc Line = Text " "
flatDoc Softline = Nil
flatDoc (FlatAlt _ b) = flatDoc b
flatDoc (Alt a _) = flatDoc a
flatDoc (AltBelow _ a _) = flatDoc a
flatDoc (Whole d) = flatDoc d
flatDoc (Hang sep d) = flatDoc (hangInline sep d)
flatDoc (Fill sf ds) = flatDoc (fillFlatDoc sf ds)
flatDoc Nil = Nil
flatDoc (Text s) = Text s
flatDoc Hardline = Hardline
flatDoc BlankLine = BlankLine
flatDoc (LineComment c) = LineComment c

-- Does the flat layout of `items` fit in `w` columns before a newline?
fits : Int -> List Item -> Bool
fits w _
  | w < 0 = False
fits _ [] = True
fits w ((Item _ _ Nil) :: z) = fits w z
fits w ((Item i m (Cat a b)) :: z) = fits w (Item i m a :: Item i m b :: z)
fits w ((Item i m (Nest j d)) :: z) = fits w (Item (i + j) m d :: z)
fits w ((Item _ _ (Text s)) :: z) = fits (w - stringLength s) z
fits w ((Item _ Flat Line) :: z) = fits (w - 1) z
fits w ((Item _ Flat Softline) :: z) = fits w z
fits _ ((Item _ Broken Line) :: _) = True
fits _ ((Item _ Broken Softline) :: _) = True
fits _ ((Item _ Broken Hardline) :: _) = True
fits _ ((Item _ Flat Hardline) :: _) = False
fits _ ((Item _ Broken BlankLine) :: _) = True
fits _ ((Item _ Flat BlankLine) :: _) = False
-- A group keeps the mode it is met in: the candidate under measurement is
-- Flat all the way down, while a group among the items that FOLLOW it on the
-- line (still in the enclosing Broken mode) may break at its own first Line —
-- so a long sibling that will break for itself never forces an earlier
-- group open.
fits w ((Item i m (Group d)) :: z) = fits w (Item i m d :: z)
-- fits always measures a FLAT layout → take the flat alternative.
fits w ((Item i m (FlatAlt _ b)) :: z) = fits w (Item i m b :: z)
fits w ((Item i m (Alt a _)) :: z) = fits w (Item i m a :: z)
fits w ((Item i m (AltBelow n a b)) :: z) =
  if i + 2 + n <= defaultWidth then
    fits w (Item i m a :: z)
  else
    fits w (Item i m b :: z)
fits w ((Item i _ (Whole d)) :: z) = fits w (Item i Flat d :: z)
fits w ((Item i m (Hang sep d)) :: z) =
  fits w (Item i m (hangInline sep d) :: z)
-- A line comment ENDS the line.  A flat candidate that would put anything
-- after it on the same line cannot be flat; one that ends its line at the
-- comment fits (everything before it fit, and `layOut` renders what follows
-- broken — see the `LineComment` arm there).
fits _ ((Item _ Flat (LineComment _)) :: z) = restEndsLine z
fits _ ((Item _ Broken (LineComment _)) :: _) = True
fits w ((Item i m (Fill sf ds)) :: z) =
  fits w (Item i m (fillFlatDoc sf ds) :: z)

-- Would the items after a flat line comment start a new line before printing
-- anything else?  (A Broken-mode line does; flat text or a flat space does not.)
restEndsLine : List Item -> Bool
restEndsLine [] = True
restEndsLine ((Item _ _ Nil) :: z) = restEndsLine z
restEndsLine ((Item i m (Cat a b)) :: z) =
  restEndsLine (Item i m a :: Item i m b :: z)
restEndsLine ((Item i m (Nest j d)) :: z) = restEndsLine (Item (i + j) m d :: z)
restEndsLine ((Item _ _ (Text s)) :: z) =
  if s == "" then restEndsLine z else False
restEndsLine ((Item _ Flat Line) :: _) = False
restEndsLine ((Item _ Flat Softline) :: z) = restEndsLine z
restEndsLine ((Item _ Broken Line) :: _) = True
restEndsLine ((Item _ Broken Softline) :: _) = True
restEndsLine ((Item _ _ Hardline) :: _) = True
restEndsLine ((Item _ _ BlankLine) :: _) = True
restEndsLine ((Item i m (Group d)) :: z) = restEndsLine (Item i m d :: z)
restEndsLine ((Item i m (FlatAlt _ b)) :: z) = restEndsLine (Item i m b :: z)
restEndsLine ((Item i m (Alt a _)) :: z) = restEndsLine (Item i m a :: z)
restEndsLine ((Item i m (AltBelow _ a _)) :: z) = restEndsLine (Item i m a :: z)
restEndsLine ((Item i _ (Whole d)) :: z) = restEndsLine (Item i Flat d :: z)
restEndsLine ((Item i m (Hang sep d)) :: z) =
  restEndsLine (Item i m (hangInline sep d) :: z)
restEndsLine ((Item _ _ (LineComment _)) :: _) = False
restEndsLine ((Item i m (Fill sf ds)) :: z) =
  restEndsLine (Item i m (fillFlatDoc sf ds) :: z)

-- `n` spaces.  Indents up to `spaceRunLen` are one slice of a shared run (one
-- allocation); deeper ones chain whole runs.
spaceRunLen : Int
spaceRunLen = 64

spaceRun : String
spaceRun = stringFromChars (arrayMake spaceRunLen ' ')

spaces : Int -> String
spaces n
  | n <= 0 = ""
  | n <= spaceRunLen = stringSlice 0 n spaceRun
  | otherwise = spaceRun ++ spaces (n - spaceRunLen)

newlineStr : Int -> String
newlineStr i = "\n" ++ spaces i

itemBroken : Item -> Item
itemBroken (Item i _ d) = Item i Broken d

-- The render loop: returns the accumulated output pieces (stringConcat'd once).
layOut : Int -> List Item -> List String
layOut _ [] = []
layOut col ((Item _ _ Nil) :: z) = layOut col z
layOut col ((Item i m (Cat a b)) :: z) =
  layOut col (Item i m a :: Item i m b :: z)
layOut col ((Item i m (Nest j d)) :: z) = layOut col (Item (i + j) m d :: z)
layOut col ((Item _ _ (Text s)) :: z) = s :: layOut (col + stringLength s) z
layOut col ((Item _ Flat Line) :: z) = " " :: layOut (col + 1) z
layOut col ((Item _ Flat Softline) :: z) = layOut col z
layOut _ ((Item i Broken Line) :: z) = newlineStr i :: layOut i z
layOut _ ((Item i Broken Softline) :: z) = newlineStr i :: layOut i z
layOut _ ((Item i _ Hardline) :: z) = newlineStr i :: layOut i z
layOut _ ((Item _ _ BlankLine) :: z) = "\n" :: layOut 0 z
layOut col ((Item i _ (Group d)) :: z) =
  let flat = Item i Flat d :: z
  if fits (defaultWidth - col) flat then
    layOut col flat
  else
    layOut col (Item i Broken d :: z)
-- FlatAlt: in Flat mode render the flat alternative `b`; in Broken mode render `a`.
layOut col ((Item i Flat (FlatAlt _ b)) :: z) = layOut col (Item i Flat b :: z)
layOut col ((Item i Broken (FlatAlt a _)) :: z) =
  layOut col (Item i Broken a :: z)
layOut col ((Item i Flat (Alt a _)) :: z) = layOut col (Item i Flat a :: z)
layOut col ((Item i Broken (Alt a b)) :: z) =
  if fits (defaultWidth - col) (Item i Broken a :: z) then
    layOut col (Item i Broken a :: z)
  else
    layOut col (Item i Broken b :: z)
layOut col ((Item i m (AltBelow _ a b)) :: z) =
  layOut col (Item i m (Alt a b) :: z)
layOut col ((Item i _ (Whole d)) :: z) = layOut col (Item i Flat d :: z)
layOut col ((Item i Flat (Hang sep d)) :: z) =
  layOut col (Item i Flat (hangInline sep d) :: z)
layOut col ((Item i Broken (Hang sep d)) :: z) =
  let inline = hangInline sep d
  if fits (defaultWidth - col) (Item i Flat inline :: z) then
    layOut col (Item i Flat inline :: z)
  else if fits (defaultWidth - i - 2) (Item (i + 2) Flat d :: z) then
    layOut col (Item i Broken (Cat (text sep) (Nest 2 (Cat Line d))) :: z)
  else
    layOut col (Item i Broken inline :: z)
-- A `--` comment runs to the end of the line, so nothing may follow it there:
-- every pending item switches to Broken mode, and the next Line/Softline (a
-- separator, a closing bracket's) starts a fresh line.
layOut col ((Item _ _ (LineComment s)) :: z) =
  "  " ++ s :: layOut (col + 2 + stringLength s) (map itemBroken z)
-- Fill, Flat mode: identical to a plain space-separated sequence.
layOut col ((Item i Flat (Fill sf ds)) :: z) =
  layOut col (Item i Flat (fillFlatDoc sf ds) :: z)
-- Fill, Broken mode: greedy packing.  The FIRST item of the whole fill takes no
-- separator and no fits-check — it is already at the fresh indent.  Every
-- later item is preceded by a space if it still fits, else by a newline at the
-- indent.
layOut col ((Item _ Broken (Fill _ [])) :: z) = layOut col z
layOut col ((Item i Broken (Fill False (d :: ds))) :: z) =
  layOut col (Item i Flat d :: Item i Broken (Fill True ds) :: z)
layOut col ((Item i Broken (Fill True (d :: ds))) :: z) =
  let rest = Item i Flat d :: Item i Broken (Fill True ds) :: z
  if fits (defaultWidth - col - 1) [Item i Flat d] then
    " " :: layOut (col + 1) rest
  else
    newlineStr i :: layOut i rest

export
render : Doc -> String
render doc = stringConcat (layOut 0 [Item 0 Broken doc])

-- Render a Doc UNCONDITIONALLY flat — every Group/Line/Softline takes its flat
-- form regardless of width.  Used to measure a `match` scrutinee (see
-- `matchScrutineeDoc`).
goFlat : List Doc -> List String
goFlat [] = []
goFlat (Nil :: z) = goFlat z
goFlat ((Text s) :: z) = s :: goFlat z
goFlat (Line :: z) = " " :: goFlat z
goFlat (Softline :: z) = goFlat z
goFlat (Hardline :: z) = " " :: goFlat z
goFlat (BlankLine :: z) = " " :: goFlat z
goFlat ((Cat a b) :: z) = goFlat (a :: b :: z)
goFlat ((Nest _ d) :: z) = goFlat (d :: z)
goFlat ((Group d) :: z) = goFlat (d :: z)
goFlat ((FlatAlt _ b) :: z) = goFlat (b :: z)
goFlat ((Alt a _) :: z) = goFlat (a :: z)
goFlat ((AltBelow _ a _) :: z) = goFlat (a :: z)
goFlat ((Whole d) :: z) = goFlat (d :: z)
goFlat ((Hang sep d) :: z) = goFlat (hangInline sep d :: z)
goFlat ((LineComment s) :: z) = "  " ++ s :: goFlat z
goFlat ((Fill sf ds) :: z) = goFlat (fillFlatDoc sf ds :: z)

export
renderFlat : Doc -> String
renderFlat d = stringConcat (goFlat [d])

-- Does the document contain a break that no layout can remove?
export
docHasHardline : Doc -> Bool
docHasHardline Hardline = True
docHasHardline BlankLine = True
docHasHardline (LineComment _) = True
docHasHardline (Cat a b) = docHasHardline a || docHasHardline b
docHasHardline (Nest _ d) = docHasHardline d
docHasHardline (Group d) = docHasHardline d
docHasHardline (FlatAlt _ b) = docHasHardline b
docHasHardline (Alt a _) = docHasHardline a
docHasHardline (Whole d) = docHasHardline d
docHasHardline (AltBelow _ a _) = docHasHardline a
docHasHardline (Hang _ d) = docHasHardline d
docHasHardline (Fill _ ds) = any docHasHardline ds
docHasHardline (Nil | Text _ | Line | Softline) = False
# DESUGAR
(DData Public "Doc" () ((variant "Nil" (ConPos)) (variant "Text" (ConPos (TyCon "String"))) (variant "Cat" (ConPos (TyCon "Doc") (TyCon "Doc"))) (variant "Line" (ConPos)) (variant "Softline" (ConPos)) (variant "Hardline" (ConPos)) (variant "BlankLine" (ConPos)) (variant "Nest" (ConPos (TyCon "Int") (TyCon "Doc"))) (variant "Group" (ConPos (TyCon "Doc"))) (variant "FlatAlt" (ConPos (TyCon "Doc") (TyCon "Doc"))) (variant "Alt" (ConPos (TyCon "Doc") (TyCon "Doc"))) (variant "AltBelow" (ConPos (TyCon "Int") (TyCon "Doc") (TyCon "Doc"))) (variant "Whole" (ConPos (TyCon "Doc"))) (variant "Hang" (ConPos (TyCon "String") (TyCon "Doc"))) (variant "LineComment" (ConPos (TyCon "String"))) (variant "Fill" (ConPos (TyCon "Bool") (TyApp (TyCon "List") (TyCon "Doc"))))) ())
(DTypeSig true "text" (TyFun (TyCon "String") (TyCon "Doc")))
(DFunDef false "text" ((PVar "s")) (EApp (EVar "Text") (EVar "s")))
(DTypeSig true "group" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "group" ((PVar "d")) (EApp (EVar "Group") (EVar "d")))
(DTypeSig true "trailingCommaDoc" (TyCon "Doc"))
(DFunDef false "trailingCommaDoc" () (EApp (EApp (EVar "FlatAlt") (EApp (EVar "text") (ELit (LString ",")))) (EVar "Nil")))
(DTypeSig true "nest" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "nest" ((PVar "d")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EVar "d")))
(DTypeSig true "sepBy" (TyFun (TyCon "Doc") (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "sepBy" (PWild (PList)) (EVar "Nil"))
(DFunDef false "sepBy" (PWild (PList (PVar "x"))) (EVar "x"))
(DFunDef false "sepBy" ((PVar "sep") (PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "Cat") (EVar "x")) (EApp (EApp (EVar "Cat") (EVar "sep")) (EApp (EApp (EVar "sepBy") (EVar "sep")) (EVar "xs")))))
(DTypeSig true "concatD" (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc")))
(DFunDef false "concatD" ((PList)) (EVar "Nil"))
(DFunDef false "concatD" ((PCons (PVar "d") (PVar "ds"))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "concatD") (EVar "ds"))))
(DTypeSig true "indentBlock" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "indentBlock" ((PVar "d")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EVar "d"))))
(DData Private "Mode" () ((variant "Flat" (ConPos)) (variant "Broken" (ConPos))) ())
(DData Private "Item" () ((variant "Item" (ConPos (TyCon "Int") (TyCon "Mode") (TyCon "Doc")))) ())
(DTypeSig false "defaultWidth" (TyCon "Int"))
(DFunDef false "defaultWidth" () (ELit (LInt 80)))
(DTypeSig false "fillFlatDoc" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "fillFlatDoc" (PWild (PList)) (EVar "Nil"))
(DFunDef false "fillFlatDoc" ((PCon "False") (PVar "ds")) (EApp (EApp (EVar "sepBy") (EVar "Line")) (EVar "ds")))
(DFunDef false "fillFlatDoc" ((PCon "True") (PVar "ds")) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "sepBy") (EVar "Line")) (EVar "ds"))))
(DTypeSig true "hangInline" (TyFun (TyCon "String") (TyFun (TyCon "Doc") (TyCon "Doc"))))
(DFunDef false "hangInline" ((PVar "sep") (PVar "d")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EVar "d"))))
(DTypeSig true "flatDoc" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "flatDoc" ((PCon "Cat" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "flatDoc") (EVar "a"))) (EApp (EVar "flatDoc") (EVar "b"))))
(DFunDef false "flatDoc" ((PCon "Nest" (PVar "j") (PVar "d"))) (EApp (EApp (EVar "Nest") (EVar "j")) (EApp (EVar "flatDoc") (EVar "d"))))
(DFunDef false "flatDoc" ((PCon "Group" (PVar "d"))) (EApp (EVar "flatDoc") (EVar "d")))
(DFunDef false "flatDoc" ((PCon "Line")) (EApp (EVar "Text") (ELit (LString " "))))
(DFunDef false "flatDoc" ((PCon "Softline")) (EVar "Nil"))
(DFunDef false "flatDoc" ((PCon "FlatAlt" PWild (PVar "b"))) (EApp (EVar "flatDoc") (EVar "b")))
(DFunDef false "flatDoc" ((PCon "Alt" (PVar "a") PWild)) (EApp (EVar "flatDoc") (EVar "a")))
(DFunDef false "flatDoc" ((PCon "AltBelow" PWild (PVar "a") PWild)) (EApp (EVar "flatDoc") (EVar "a")))
(DFunDef false "flatDoc" ((PCon "Whole" (PVar "d"))) (EApp (EVar "flatDoc") (EVar "d")))
(DFunDef false "flatDoc" ((PCon "Hang" (PVar "sep") (PVar "d"))) (EApp (EVar "flatDoc") (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))))
(DFunDef false "flatDoc" ((PCon "Fill" (PVar "sf") (PVar "ds"))) (EApp (EVar "flatDoc") (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds"))))
(DFunDef false "flatDoc" ((PCon "Nil")) (EVar "Nil"))
(DFunDef false "flatDoc" ((PCon "Text" (PVar "s"))) (EApp (EVar "Text") (EVar "s")))
(DFunDef false "flatDoc" ((PCon "Hardline")) (EVar "Hardline"))
(DFunDef false "flatDoc" ((PCon "BlankLine")) (EVar "BlankLine"))
(DFunDef false "flatDoc" ((PCon "LineComment" (PVar "c"))) (EApp (EVar "LineComment") (EVar "c")))
(DTypeSig false "fits" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Item")) (TyCon "Bool"))))
(DFunDef false "fits" ((PVar "w") PWild) (EIf (EBinOp "<" (EVar "w") (ELit (LInt 0))) (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "fits" (PWild (PList)) (EVar "True"))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" PWild PWild (PCon "Nil")) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EVar "z")))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Cat" (PVar "a") (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z")))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Nest" (PVar "j") (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EBinOp "+" (EVar "i") (EVar "j"))) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" PWild PWild (PCon "Text" (PVar "s"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "w") (EApp (EVar "stringLength") (EVar "s")))) (EVar "z")))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Line")) (PVar "z"))) (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "w") (ELit (LInt 1)))) (EVar "z")))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Softline")) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EVar "z")))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "Line")) PWild)) (EVar "True"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "Softline")) PWild)) (EVar "True"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "Hardline")) PWild)) (EVar "True"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Hardline")) PWild)) (EVar "False"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "BlankLine")) PWild)) (EVar "True"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Flat") (PCon "BlankLine")) PWild)) (EVar "False"))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Group" (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "FlatAlt" PWild (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Alt" (PVar "a") PWild)) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "AltBelow" (PVar "n") (PVar "a") (PVar "b"))) (PVar "z"))) (EIf (EBinOp "<=" (EBinOp "+" (EBinOp "+" (EVar "i") (ELit (LInt 2))) (EVar "n")) (EVar "defaultWidth")) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z")))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") PWild (PCon "Whole" (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Hang" (PVar "sep") (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))) (EVar "z"))))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Flat") (PCon "LineComment" PWild)) (PVar "z"))) (EApp (EVar "restEndsLine") (EVar "z")))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "LineComment" PWild)) PWild)) (EVar "True"))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Fill" (PVar "sf") (PVar "ds"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds"))) (EVar "z"))))
(DTypeSig false "restEndsLine" (TyFun (TyApp (TyCon "List") (TyCon "Item")) (TyCon "Bool")))
(DFunDef false "restEndsLine" ((PList)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "Nil")) (PVar "z"))) (EApp (EVar "restEndsLine") (EVar "z")))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Cat" (PVar "a") (PVar "b"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z")))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Nest" (PVar "j") (PVar "d"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EBinOp "+" (EVar "i") (EVar "j"))) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "Text" (PVar "s"))) (PVar "z"))) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EVar "restEndsLine") (EVar "z")) (EVar "False")))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild (PCon "Flat") (PCon "Line")) PWild)) (EVar "False"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild (PCon "Flat") (PCon "Softline")) (PVar "z"))) (EApp (EVar "restEndsLine") (EVar "z")))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild (PCon "Broken") (PCon "Line")) PWild)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild (PCon "Broken") (PCon "Softline")) PWild)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "Hardline")) PWild)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "BlankLine")) PWild)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Group" (PVar "d"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "FlatAlt" PWild (PVar "b"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Alt" (PVar "a") PWild)) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "AltBelow" PWild (PVar "a") PWild)) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") PWild (PCon "Whole" (PVar "d"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Hang" (PVar "sep") (PVar "d"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "LineComment" PWild)) PWild)) (EVar "False"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Fill" (PVar "sf") (PVar "ds"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds"))) (EVar "z"))))
(DTypeSig false "spaceRunLen" (TyCon "Int"))
(DFunDef false "spaceRunLen" () (ELit (LInt 64)))
(DTypeSig false "spaceRun" (TyCon "String"))
(DFunDef false "spaceRun" () (EApp (EVar "stringFromChars") (EApp (EApp (EVar "arrayMake") (EVar "spaceRunLen")) (ELit (LChar " ")))))
(DTypeSig false "spaces" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "spaces" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ELit (LString "")) (EIf (EBinOp "<=" (EVar "n") (EVar "spaceRunLen")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "n")) (EVar "spaceRun")) (EIf (EVar "otherwise") (EBinOp "++" (EVar "spaceRun") (EApp (EVar "spaces") (EBinOp "-" (EVar "n") (EVar "spaceRunLen")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "newlineStr" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "newlineStr" ((PVar "i")) (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "spaces") (EVar "i"))))
(DTypeSig false "itemBroken" (TyFun (TyCon "Item") (TyCon "Item")))
(DFunDef false "itemBroken" ((PCon "Item" (PVar "i") PWild (PVar "d"))) (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "d")))
(DTypeSig false "layOut" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Item")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "layOut" (PWild (PList)) (EListLit))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" PWild PWild (PCon "Nil")) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EVar "z")))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Cat" (PVar "a") (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z")))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Nest" (PVar "j") (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EBinOp "+" (EVar "i") (EVar "j"))) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" PWild PWild (PCon "Text" (PVar "s"))) (PVar "z"))) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "layOut") (EBinOp "+" (EVar "col") (EApp (EVar "stringLength") (EVar "s")))) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Line")) (PVar "z"))) (EBinOp "::" (ELit (LString " ")) (EApp (EApp (EVar "layOut") (EBinOp "+" (EVar "col") (ELit (LInt 1)))) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Softline")) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EVar "z")))
(DFunDef false "layOut" (PWild (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Line")) (PVar "z"))) (EBinOp "::" (EApp (EVar "newlineStr") (EVar "i")) (EApp (EApp (EVar "layOut") (EVar "i")) (EVar "z"))))
(DFunDef false "layOut" (PWild (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Softline")) (PVar "z"))) (EBinOp "::" (EApp (EVar "newlineStr") (EVar "i")) (EApp (EApp (EVar "layOut") (EVar "i")) (EVar "z"))))
(DFunDef false "layOut" (PWild (PCons (PCon "Item" (PVar "i") PWild (PCon "Hardline")) (PVar "z"))) (EBinOp "::" (EApp (EVar "newlineStr") (EVar "i")) (EApp (EApp (EVar "layOut") (EVar "i")) (EVar "z"))))
(DFunDef false "layOut" (PWild (PCons (PCon "Item" PWild PWild (PCon "BlankLine")) (PVar "z"))) (EBinOp "::" (ELit (LString "\n")) (EApp (EApp (EVar "layOut") (ELit (LInt 0))) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") PWild (PCon "Group" (PVar "d"))) (PVar "z"))) (EBlock (DoLet false false (PVar "flat") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EVar "z"))) (DoExpr (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "defaultWidth") (EVar "col"))) (EVar "flat")) (EApp (EApp (EVar "layOut") (EVar "col")) (EVar "flat")) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "d")) (EVar "z")))))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Flat") (PCon "FlatAlt" PWild (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "b")) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "FlatAlt" (PVar "a") PWild)) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "a")) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Flat") (PCon "Alt" (PVar "a") PWild)) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "a")) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Alt" (PVar "a") (PVar "b"))) (PVar "z"))) (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "defaultWidth") (EVar "col"))) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "a")) (EVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "a")) (EVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "b")) (EVar "z")))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "AltBelow" PWild (PVar "a") (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "Alt") (EVar "a")) (EVar "b"))) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") PWild (PCon "Whole" (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Flat") (PCon "Hang" (PVar "sep") (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Hang" (PVar "sep") (PVar "d"))) (PVar "z"))) (EBlock (DoLet false false (PVar "inline") (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))) (DoExpr (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "defaultWidth") (EVar "col"))) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "inline")) (EVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "inline")) (EVar "z"))) (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EBinOp "-" (EVar "defaultWidth") (EVar "i")) (ELit (LInt 2)))) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "Flat")) (EVar "d")) (EVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Line")) (EVar "d"))))) (EVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "inline")) (EVar "z"))))))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" PWild PWild (PCon "LineComment" (PVar "s"))) (PVar "z"))) (EBinOp "::" (EBinOp "++" (ELit (LString "  ")) (EVar "s")) (EApp (EApp (EVar "layOut") (EBinOp "+" (EBinOp "+" (EVar "col") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "s")))) (EApp (EApp (EVar "map") (EVar "itemBroken")) (EVar "z")))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Flat") (PCon "Fill" (PVar "sf") (PVar "ds"))) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds"))) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" PWild (PCon "Broken") (PCon "Fill" PWild (PList))) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EVar "z")))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Fill" (PCon "False") (PCons (PVar "d") (PVar "ds")))) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EApp (EApp (EVar "Fill") (EVar "True")) (EVar "ds"))) (EVar "z")))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Fill" (PCon "True") (PCons (PVar "d") (PVar "ds")))) (PVar "z"))) (EBlock (DoLet false false (PVar "rest") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EApp (EApp (EVar "Fill") (EVar "True")) (EVar "ds"))) (EVar "z")))) (DoExpr (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EBinOp "-" (EVar "defaultWidth") (EVar "col")) (ELit (LInt 1)))) (EListLit (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")))) (EBinOp "::" (ELit (LString " ")) (EApp (EApp (EVar "layOut") (EBinOp "+" (EVar "col") (ELit (LInt 1)))) (EVar "rest"))) (EBinOp "::" (EApp (EVar "newlineStr") (EVar "i")) (EApp (EApp (EVar "layOut") (EVar "i")) (EVar "rest")))))))
(DTypeSig true "render" (TyFun (TyCon "Doc") (TyCon "String")))
(DFunDef false "render" ((PVar "doc")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "layOut") (ELit (LInt 0))) (EListLit (EApp (EApp (EApp (EVar "Item") (ELit (LInt 0))) (EVar "Broken")) (EVar "doc"))))))
(DTypeSig false "goFlat" (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "goFlat" ((PList)) (EListLit))
(DFunDef false "goFlat" ((PCons (PCon "Nil") (PVar "z"))) (EApp (EVar "goFlat") (EVar "z")))
(DFunDef false "goFlat" ((PCons (PCon "Text" (PVar "s")) (PVar "z"))) (EBinOp "::" (EVar "s") (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Line") (PVar "z"))) (EBinOp "::" (ELit (LString " ")) (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Softline") (PVar "z"))) (EApp (EVar "goFlat") (EVar "z")))
(DFunDef false "goFlat" ((PCons (PCon "Hardline") (PVar "z"))) (EBinOp "::" (ELit (LString " ")) (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "BlankLine") (PVar "z"))) (EBinOp "::" (ELit (LString " ")) (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Cat" (PVar "a") (PVar "b")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "z")))))
(DFunDef false "goFlat" ((PCons (PCon "Nest" PWild (PVar "d")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "d") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Group" (PVar "d")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "d") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "FlatAlt" PWild (PVar "b")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "b") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Alt" (PVar "a") PWild) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "a") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "AltBelow" PWild (PVar "a") PWild) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "a") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Whole" (PVar "d")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "d") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Hang" (PVar "sep") (PVar "d")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d")) (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "LineComment" (PVar "s")) (PVar "z"))) (EBinOp "::" (EBinOp "++" (ELit (LString "  ")) (EVar "s")) (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Fill" (PVar "sf") (PVar "ds")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds")) (EVar "z"))))
(DTypeSig true "renderFlat" (TyFun (TyCon "Doc") (TyCon "String")))
(DFunDef false "renderFlat" ((PVar "d")) (EApp (EVar "stringConcat") (EApp (EVar "goFlat") (EListLit (EVar "d")))))
(DTypeSig true "docHasHardline" (TyFun (TyCon "Doc") (TyCon "Bool")))
(DFunDef false "docHasHardline" ((PCon "Hardline")) (EVar "True"))
(DFunDef false "docHasHardline" ((PCon "BlankLine")) (EVar "True"))
(DFunDef false "docHasHardline" ((PCon "LineComment" PWild)) (EVar "True"))
(DFunDef false "docHasHardline" ((PCon "Cat" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "docHasHardline") (EVar "a")) (EApp (EVar "docHasHardline") (EVar "b"))))
(DFunDef false "docHasHardline" ((PCon "Nest" PWild (PVar "d"))) (EApp (EVar "docHasHardline") (EVar "d")))
(DFunDef false "docHasHardline" ((PCon "Group" (PVar "d"))) (EApp (EVar "docHasHardline") (EVar "d")))
(DFunDef false "docHasHardline" ((PCon "FlatAlt" PWild (PVar "b"))) (EApp (EVar "docHasHardline") (EVar "b")))
(DFunDef false "docHasHardline" ((PCon "Alt" (PVar "a") PWild)) (EApp (EVar "docHasHardline") (EVar "a")))
(DFunDef false "docHasHardline" ((PCon "Whole" (PVar "d"))) (EApp (EVar "docHasHardline") (EVar "d")))
(DFunDef false "docHasHardline" ((PCon "AltBelow" PWild (PVar "a") PWild)) (EApp (EVar "docHasHardline") (EVar "a")))
(DFunDef false "docHasHardline" ((PCon "Hang" PWild (PVar "d"))) (EApp (EVar "docHasHardline") (EVar "d")))
(DFunDef false "docHasHardline" ((PCon "Fill" PWild (PVar "ds"))) (EApp (EApp (EVar "any") (EVar "docHasHardline")) (EVar "ds")))
(DFunDef false "docHasHardline" ((POr (PCon "Nil") (PCon "Text" PWild) (PCon "Line") (PCon "Softline"))) (EVar "False"))
# MARK
(DData Public "Doc" () ((variant "Nil" (ConPos)) (variant "Text" (ConPos (TyCon "String"))) (variant "Cat" (ConPos (TyCon "Doc") (TyCon "Doc"))) (variant "Line" (ConPos)) (variant "Softline" (ConPos)) (variant "Hardline" (ConPos)) (variant "BlankLine" (ConPos)) (variant "Nest" (ConPos (TyCon "Int") (TyCon "Doc"))) (variant "Group" (ConPos (TyCon "Doc"))) (variant "FlatAlt" (ConPos (TyCon "Doc") (TyCon "Doc"))) (variant "Alt" (ConPos (TyCon "Doc") (TyCon "Doc"))) (variant "AltBelow" (ConPos (TyCon "Int") (TyCon "Doc") (TyCon "Doc"))) (variant "Whole" (ConPos (TyCon "Doc"))) (variant "Hang" (ConPos (TyCon "String") (TyCon "Doc"))) (variant "LineComment" (ConPos (TyCon "String"))) (variant "Fill" (ConPos (TyCon "Bool") (TyApp (TyCon "List") (TyCon "Doc"))))) ())
(DTypeSig true "text" (TyFun (TyCon "String") (TyCon "Doc")))
(DFunDef false "text" ((PVar "s")) (EApp (EVar "Text") (EVar "s")))
(DTypeSig true "group" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "group" ((PVar "d")) (EApp (EVar "Group") (EVar "d")))
(DTypeSig true "trailingCommaDoc" (TyCon "Doc"))
(DFunDef false "trailingCommaDoc" () (EApp (EApp (EVar "FlatAlt") (EApp (EVar "text") (ELit (LString ",")))) (EVar "Nil")))
(DTypeSig true "nest" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "nest" ((PVar "d")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EVar "d")))
(DTypeSig true "sepBy" (TyFun (TyCon "Doc") (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "sepBy" (PWild (PList)) (EVar "Nil"))
(DFunDef false "sepBy" (PWild (PList (PVar "x"))) (EVar "x"))
(DFunDef false "sepBy" ((PVar "sep") (PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "Cat") (EVar "x")) (EApp (EApp (EVar "Cat") (EVar "sep")) (EApp (EApp (EVar "sepBy") (EVar "sep")) (EVar "xs")))))
(DTypeSig true "concatD" (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc")))
(DFunDef false "concatD" ((PList)) (EVar "Nil"))
(DFunDef false "concatD" ((PCons (PVar "d") (PVar "ds"))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "concatD") (EVar "ds"))))
(DTypeSig true "indentBlock" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "indentBlock" ((PVar "d")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EVar "d"))))
(DData Private "Mode" () ((variant "Flat" (ConPos)) (variant "Broken" (ConPos))) ())
(DData Private "Item" () ((variant "Item" (ConPos (TyCon "Int") (TyCon "Mode") (TyCon "Doc")))) ())
(DTypeSig false "defaultWidth" (TyCon "Int"))
(DFunDef false "defaultWidth" () (ELit (LInt 80)))
(DTypeSig false "fillFlatDoc" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "fillFlatDoc" (PWild (PList)) (EVar "Nil"))
(DFunDef false "fillFlatDoc" ((PCon "False") (PVar "ds")) (EApp (EApp (EVar "sepBy") (EVar "Line")) (EVar "ds")))
(DFunDef false "fillFlatDoc" ((PCon "True") (PVar "ds")) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "sepBy") (EVar "Line")) (EVar "ds"))))
(DTypeSig true "hangInline" (TyFun (TyCon "String") (TyFun (TyCon "Doc") (TyCon "Doc"))))
(DFunDef false "hangInline" ((PVar "sep") (PVar "d")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EVar "d"))))
(DTypeSig true "flatDoc" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "flatDoc" ((PCon "Cat" (PVar "a") (PVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "flatDoc") (EVar "a"))) (EApp (EVar "flatDoc") (EVar "b"))))
(DFunDef false "flatDoc" ((PCon "Nest" (PVar "j") (PVar "d"))) (EApp (EApp (EVar "Nest") (EVar "j")) (EApp (EVar "flatDoc") (EVar "d"))))
(DFunDef false "flatDoc" ((PCon "Group" (PVar "d"))) (EApp (EVar "flatDoc") (EVar "d")))
(DFunDef false "flatDoc" ((PCon "Line")) (EApp (EVar "Text") (ELit (LString " "))))
(DFunDef false "flatDoc" ((PCon "Softline")) (EVar "Nil"))
(DFunDef false "flatDoc" ((PCon "FlatAlt" PWild (PVar "b"))) (EApp (EVar "flatDoc") (EVar "b")))
(DFunDef false "flatDoc" ((PCon "Alt" (PVar "a") PWild)) (EApp (EVar "flatDoc") (EVar "a")))
(DFunDef false "flatDoc" ((PCon "AltBelow" PWild (PVar "a") PWild)) (EApp (EVar "flatDoc") (EVar "a")))
(DFunDef false "flatDoc" ((PCon "Whole" (PVar "d"))) (EApp (EVar "flatDoc") (EVar "d")))
(DFunDef false "flatDoc" ((PCon "Hang" (PVar "sep") (PVar "d"))) (EApp (EVar "flatDoc") (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))))
(DFunDef false "flatDoc" ((PCon "Fill" (PVar "sf") (PVar "ds"))) (EApp (EVar "flatDoc") (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds"))))
(DFunDef false "flatDoc" ((PCon "Nil")) (EVar "Nil"))
(DFunDef false "flatDoc" ((PCon "Text" (PVar "s"))) (EApp (EVar "Text") (EVar "s")))
(DFunDef false "flatDoc" ((PCon "Hardline")) (EVar "Hardline"))
(DFunDef false "flatDoc" ((PCon "BlankLine")) (EVar "BlankLine"))
(DFunDef false "flatDoc" ((PCon "LineComment" (PVar "c"))) (EApp (EVar "LineComment") (EVar "c")))
(DTypeSig false "fits" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Item")) (TyCon "Bool"))))
(DFunDef false "fits" ((PVar "w") PWild) (EIf (EBinOp "<" (EVar "w") (ELit (LInt 0))) (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "fits" (PWild (PList)) (EVar "True"))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" PWild PWild (PCon "Nil")) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EVar "z")))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Cat" (PVar "a") (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z")))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Nest" (PVar "j") (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EBinOp "+" (EVar "i") (EVar "j"))) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" PWild PWild (PCon "Text" (PVar "s"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "w") (EApp (EVar "stringLength") (EVar "s")))) (EVar "z")))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Line")) (PVar "z"))) (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "w") (ELit (LInt 1)))) (EVar "z")))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Softline")) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EVar "z")))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "Line")) PWild)) (EVar "True"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "Softline")) PWild)) (EVar "True"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "Hardline")) PWild)) (EVar "True"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Hardline")) PWild)) (EVar "False"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "BlankLine")) PWild)) (EVar "True"))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Flat") (PCon "BlankLine")) PWild)) (EVar "False"))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Group" (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "FlatAlt" PWild (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Alt" (PVar "a") PWild)) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "AltBelow" (PVar "n") (PVar "a") (PVar "b"))) (PVar "z"))) (EIf (EBinOp "<=" (EBinOp "+" (EBinOp "+" (EVar "i") (ELit (LInt 2))) (EVar "n")) (EVar "defaultWidth")) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z")))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") PWild (PCon "Whole" (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EVar "z"))))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Hang" (PVar "sep") (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))) (EVar "z"))))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Flat") (PCon "LineComment" PWild)) (PVar "z"))) (EApp (EVar "restEndsLine") (EVar "z")))
(DFunDef false "fits" (PWild (PCons (PCon "Item" PWild (PCon "Broken") (PCon "LineComment" PWild)) PWild)) (EVar "True"))
(DFunDef false "fits" ((PVar "w") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Fill" (PVar "sf") (PVar "ds"))) (PVar "z"))) (EApp (EApp (EVar "fits") (EVar "w")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds"))) (EVar "z"))))
(DTypeSig false "restEndsLine" (TyFun (TyApp (TyCon "List") (TyCon "Item")) (TyCon "Bool")))
(DFunDef false "restEndsLine" ((PList)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "Nil")) (PVar "z"))) (EApp (EVar "restEndsLine") (EVar "z")))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Cat" (PVar "a") (PVar "b"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z")))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Nest" (PVar "j") (PVar "d"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EBinOp "+" (EVar "i") (EVar "j"))) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "Text" (PVar "s"))) (PVar "z"))) (EIf (EBinOp "==" (EVar "s") (ELit (LString ""))) (EApp (EVar "restEndsLine") (EVar "z")) (EVar "False")))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild (PCon "Flat") (PCon "Line")) PWild)) (EVar "False"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild (PCon "Flat") (PCon "Softline")) (PVar "z"))) (EApp (EVar "restEndsLine") (EVar "z")))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild (PCon "Broken") (PCon "Line")) PWild)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild (PCon "Broken") (PCon "Softline")) PWild)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "Hardline")) PWild)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "BlankLine")) PWild)) (EVar "True"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Group" (PVar "d"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "FlatAlt" PWild (PVar "b"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Alt" (PVar "a") PWild)) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "AltBelow" PWild (PVar "a") PWild)) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") PWild (PCon "Whole" (PVar "d"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Hang" (PVar "sep") (PVar "d"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))) (EVar "z"))))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" PWild PWild (PCon "LineComment" PWild)) PWild)) (EVar "False"))
(DFunDef false "restEndsLine" ((PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Fill" (PVar "sf") (PVar "ds"))) (PVar "z"))) (EApp (EVar "restEndsLine") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds"))) (EVar "z"))))
(DTypeSig false "spaceRunLen" (TyCon "Int"))
(DFunDef false "spaceRunLen" () (ELit (LInt 64)))
(DTypeSig false "spaceRun" (TyCon "String"))
(DFunDef false "spaceRun" () (EApp (EVar "stringFromChars") (EApp (EApp (EVar "arrayMake") (EVar "spaceRunLen")) (ELit (LChar " ")))))
(DTypeSig false "spaces" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "spaces" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ELit (LString "")) (EIf (EBinOp "<=" (EVar "n") (EVar "spaceRunLen")) (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "n")) (EVar "spaceRun")) (EIf (EVar "otherwise") (EBinOp "++" (EVar "spaceRun") (EApp (EVar "spaces") (EBinOp "-" (EVar "n") (EVar "spaceRunLen")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "newlineStr" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "newlineStr" ((PVar "i")) (EBinOp "++" (ELit (LString "\n")) (EApp (EVar "spaces") (EVar "i"))))
(DTypeSig false "itemBroken" (TyFun (TyCon "Item") (TyCon "Item")))
(DFunDef false "itemBroken" ((PCon "Item" (PVar "i") PWild (PVar "d"))) (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "d")))
(DTypeSig false "layOut" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Item")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "layOut" (PWild (PList)) (EListLit))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" PWild PWild (PCon "Nil")) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EVar "z")))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Cat" (PVar "a") (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "a")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EVar "b")) (EVar "z")))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "Nest" (PVar "j") (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EBinOp "+" (EVar "i") (EVar "j"))) (EVar "m")) (EVar "d")) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" PWild PWild (PCon "Text" (PVar "s"))) (PVar "z"))) (EBinOp "::" (EVar "s") (EApp (EApp (EVar "layOut") (EBinOp "+" (EVar "col") (EApp (EVar "stringLength") (EVar "s")))) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Line")) (PVar "z"))) (EBinOp "::" (ELit (LString " ")) (EApp (EApp (EVar "layOut") (EBinOp "+" (EVar "col") (ELit (LInt 1)))) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" PWild (PCon "Flat") (PCon "Softline")) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EVar "z")))
(DFunDef false "layOut" (PWild (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Line")) (PVar "z"))) (EBinOp "::" (EApp (EVar "newlineStr") (EVar "i")) (EApp (EApp (EVar "layOut") (EVar "i")) (EVar "z"))))
(DFunDef false "layOut" (PWild (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Softline")) (PVar "z"))) (EBinOp "::" (EApp (EVar "newlineStr") (EVar "i")) (EApp (EApp (EVar "layOut") (EVar "i")) (EVar "z"))))
(DFunDef false "layOut" (PWild (PCons (PCon "Item" (PVar "i") PWild (PCon "Hardline")) (PVar "z"))) (EBinOp "::" (EApp (EVar "newlineStr") (EVar "i")) (EApp (EApp (EVar "layOut") (EVar "i")) (EVar "z"))))
(DFunDef false "layOut" (PWild (PCons (PCon "Item" PWild PWild (PCon "BlankLine")) (PVar "z"))) (EBinOp "::" (ELit (LString "\n")) (EApp (EApp (EVar "layOut") (ELit (LInt 0))) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") PWild (PCon "Group" (PVar "d"))) (PVar "z"))) (EBlock (DoLet false false (PVar "flat") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EVar "z"))) (DoExpr (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "defaultWidth") (EVar "col"))) (EDictApp "flat")) (EApp (EApp (EVar "layOut") (EVar "col")) (EDictApp "flat")) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "d")) (EVar "z")))))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Flat") (PCon "FlatAlt" PWild (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "b")) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "FlatAlt" (PVar "a") PWild)) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "a")) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Flat") (PCon "Alt" (PVar "a") PWild)) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "a")) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Alt" (PVar "a") (PVar "b"))) (PVar "z"))) (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "defaultWidth") (EVar "col"))) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "a")) (EVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "a")) (EVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "b")) (EVar "z")))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PVar "m") (PCon "AltBelow" PWild (PVar "a") (PVar "b"))) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "m")) (EApp (EApp (EVar "Alt") (EVar "a")) (EVar "b"))) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") PWild (PCon "Whole" (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Flat") (PCon "Hang" (PVar "sep") (PVar "d"))) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Hang" (PVar "sep") (PVar "d"))) (PVar "z"))) (EBlock (DoLet false false (PVar "inline") (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d"))) (DoExpr (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EVar "defaultWidth") (EVar "col"))) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "inline")) (EVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "inline")) (EVar "z"))) (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EBinOp "-" (EVar "defaultWidth") (EVar "i")) (ELit (LInt 2)))) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "Flat")) (EVar "d")) (EVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Line")) (EVar "d"))))) (EVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EVar "inline")) (EVar "z"))))))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" PWild PWild (PCon "LineComment" (PVar "s"))) (PVar "z"))) (EBinOp "::" (EBinOp "++" (ELit (LString "  ")) (EVar "s")) (EApp (EApp (EVar "layOut") (EBinOp "+" (EBinOp "+" (EVar "col") (ELit (LInt 2))) (EApp (EVar "stringLength") (EVar "s")))) (EApp (EApp (EMethodRef "map") (EVar "itemBroken")) (EVar "z")))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Flat") (PCon "Fill" (PVar "sf") (PVar "ds"))) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds"))) (EVar "z"))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" PWild (PCon "Broken") (PCon "Fill" PWild (PList))) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EVar "z")))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Fill" (PCon "False") (PCons (PVar "d") (PVar "ds")))) (PVar "z"))) (EApp (EApp (EVar "layOut") (EVar "col")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EApp (EApp (EVar "Fill") (EVar "True")) (EVar "ds"))) (EVar "z")))))
(DFunDef false "layOut" ((PVar "col") (PCons (PCon "Item" (PVar "i") (PCon "Broken") (PCon "Fill" (PCon "True") (PCons (PVar "d") (PVar "ds")))) (PVar "z"))) (EBlock (DoLet false false (PVar "rest") (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")) (EBinOp "::" (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Broken")) (EApp (EApp (EVar "Fill") (EVar "True")) (EVar "ds"))) (EVar "z")))) (DoExpr (EIf (EApp (EApp (EVar "fits") (EBinOp "-" (EBinOp "-" (EVar "defaultWidth") (EVar "col")) (ELit (LInt 1)))) (EListLit (EApp (EApp (EApp (EVar "Item") (EVar "i")) (EVar "Flat")) (EVar "d")))) (EBinOp "::" (ELit (LString " ")) (EApp (EApp (EVar "layOut") (EBinOp "+" (EVar "col") (ELit (LInt 1)))) (EVar "rest"))) (EBinOp "::" (EApp (EVar "newlineStr") (EVar "i")) (EApp (EApp (EVar "layOut") (EVar "i")) (EVar "rest")))))))
(DTypeSig true "render" (TyFun (TyCon "Doc") (TyCon "String")))
(DFunDef false "render" ((PVar "doc")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "layOut") (ELit (LInt 0))) (EListLit (EApp (EApp (EApp (EVar "Item") (ELit (LInt 0))) (EVar "Broken")) (EVar "doc"))))))
(DTypeSig false "goFlat" (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "goFlat" ((PList)) (EListLit))
(DFunDef false "goFlat" ((PCons (PCon "Nil") (PVar "z"))) (EApp (EVar "goFlat") (EVar "z")))
(DFunDef false "goFlat" ((PCons (PCon "Text" (PVar "s")) (PVar "z"))) (EBinOp "::" (EVar "s") (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Line") (PVar "z"))) (EBinOp "::" (ELit (LString " ")) (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Softline") (PVar "z"))) (EApp (EVar "goFlat") (EVar "z")))
(DFunDef false "goFlat" ((PCons (PCon "Hardline") (PVar "z"))) (EBinOp "::" (ELit (LString " ")) (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "BlankLine") (PVar "z"))) (EBinOp "::" (ELit (LString " ")) (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Cat" (PVar "a") (PVar "b")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "a") (EBinOp "::" (EVar "b") (EVar "z")))))
(DFunDef false "goFlat" ((PCons (PCon "Nest" PWild (PVar "d")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "d") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Group" (PVar "d")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "d") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "FlatAlt" PWild (PVar "b")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "b") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Alt" (PVar "a") PWild) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "a") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "AltBelow" PWild (PVar "a") PWild) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "a") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Whole" (PVar "d")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EVar "d") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Hang" (PVar "sep") (PVar "d")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d")) (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "LineComment" (PVar "s")) (PVar "z"))) (EBinOp "::" (EBinOp "++" (ELit (LString "  ")) (EVar "s")) (EApp (EVar "goFlat") (EVar "z"))))
(DFunDef false "goFlat" ((PCons (PCon "Fill" (PVar "sf") (PVar "ds")) (PVar "z"))) (EApp (EVar "goFlat") (EBinOp "::" (EApp (EApp (EVar "fillFlatDoc") (EVar "sf")) (EVar "ds")) (EVar "z"))))
(DTypeSig true "renderFlat" (TyFun (TyCon "Doc") (TyCon "String")))
(DFunDef false "renderFlat" ((PVar "d")) (EApp (EVar "stringConcat") (EApp (EVar "goFlat") (EListLit (EVar "d")))))
(DTypeSig true "docHasHardline" (TyFun (TyCon "Doc") (TyCon "Bool")))
(DFunDef false "docHasHardline" ((PCon "Hardline")) (EVar "True"))
(DFunDef false "docHasHardline" ((PCon "BlankLine")) (EVar "True"))
(DFunDef false "docHasHardline" ((PCon "LineComment" PWild)) (EVar "True"))
(DFunDef false "docHasHardline" ((PCon "Cat" (PVar "a") (PVar "b"))) (EBinOp "||" (EApp (EVar "docHasHardline") (EVar "a")) (EApp (EVar "docHasHardline") (EVar "b"))))
(DFunDef false "docHasHardline" ((PCon "Nest" PWild (PVar "d"))) (EApp (EVar "docHasHardline") (EVar "d")))
(DFunDef false "docHasHardline" ((PCon "Group" (PVar "d"))) (EApp (EVar "docHasHardline") (EVar "d")))
(DFunDef false "docHasHardline" ((PCon "FlatAlt" PWild (PVar "b"))) (EApp (EVar "docHasHardline") (EVar "b")))
(DFunDef false "docHasHardline" ((PCon "Alt" (PVar "a") PWild)) (EApp (EVar "docHasHardline") (EVar "a")))
(DFunDef false "docHasHardline" ((PCon "Whole" (PVar "d"))) (EApp (EVar "docHasHardline") (EVar "d")))
(DFunDef false "docHasHardline" ((PCon "AltBelow" PWild (PVar "a") PWild)) (EApp (EVar "docHasHardline") (EVar "a")))
(DFunDef false "docHasHardline" ((PCon "Hang" PWild (PVar "d"))) (EApp (EVar "docHasHardline") (EVar "d")))
(DFunDef false "docHasHardline" ((PCon "Fill" PWild (PVar "ds"))) (EApp (EApp (EDictApp "any") (EVar "docHasHardline")) (EVar "ds")))
(DFunDef false "docHasHardline" ((POr (PCon "Nil") (PCon "Text" PWild) (PCon "Line") (PCon "Softline"))) (EVar "False"))
