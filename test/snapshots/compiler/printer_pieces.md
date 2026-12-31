# META
source_lines=246
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/printer_pieces.mdk — a run of layout units with the comments and blank lines
-- between them: the elements of a literal, the statements of a block, the arms of a match.

import frontend.ast.{Loc(..), Expr}
import list.{sortBy}
import support.util.{isEmptyL}
import tools.printer_comments.{
  PComment, pcLine, pcText, pcEndLine, commentBoundRef, declBoundRef, popBefore,
  popTrailingAt, popDanglingBefore, noClaimRef, pendingWithin
}
import tools.printer_doc.{Doc(..), text, group, trailingCommaDoc, nest, concatD}
import tools.printer_spans.{Span(..), spansOf, exprSpan, cmpPos, posLowerBound}

-- A layout unit: its source span (start line, start column, end line, end
-- column) and its doc builder.
public export data Piece = Piece Int Int Int Int (Unit -> Doc)

-- A rendered piece: whether a blank line precedes it, and its doc with any
-- leading/trailing comments folded in.
data PieceOut = PieceOut Bool Doc

export
pieceOutDoc : PieceOut -> Doc
pieceOutDoc (PieceOut _ d) = d

-- Render the pieces in order.  `sepAfter isLast` is glued right after each
-- piece's doc, BEFORE its trailing comment (a comma must precede `-- note`).
-- An expression-level sequence (elements, arguments, operands): a standalone
-- comment after its LAST piece belongs to it only when indented STRICTLY
-- deeper than its first piece — one at the same column documents the
-- enclosing sequence's next unit (the next list element, say), whose first
-- token shares that column.  In a literal whose closing bracket bounds its comments
-- (`withinBrackets`) nothing follows its last piece, so there the column is enough.
export
pieceDocs : (Bool -> Doc) -> List Piece -> List PieceOut
pieceDocs sepAfter ps =
  let (bound, bracketed) = !declBoundRef
  declBoundRef := (bound, False)
  let deeper = if bracketed then 0 else 1
  pieceDocsGo sepAfter (firstPieceCol ps + deeper) 0 ps

-- A statement-level sequence (statements, arms, guards, methods, clauses):
-- one line per piece, so a trailing standalone comment AT the pieces' column
-- is still inside the sequence.
export
pieceDocsHard : List Piece -> List PieceOut
pieceDocsHard ps =
  bracketed False (_ => pieceDocsGo noSep (firstPieceCol ps) 0 ps)

firstPieceCol : List Piece -> Int
firstPieceCol ((Piece _ sc _ _ _) :: _) = sc
firstPieceCol [] = 0

-- `dangCol` is the column a standalone comment after the LAST piece must reach
-- to belong to this sequence; a shallower one is left for the enclosing
-- sequence's next unit.  Such a comment is claimed at all only when nothing
-- follows this sequence in the declaration — otherwise the enclosing
-- sequence's next unit takes it as its leading comment.
pieceDocsGo : (Bool -> Doc) -> Int -> Int -> List Piece -> List PieceOut
pieceDocsGo sepAfter dangCol prevEnd0 pieces = go prevEnd0 pieces
  where
    go _ [] = []
    go prevEnd ((Piece s _sc en ec mk) :: rest) =
      let isLast = isEmptyL rest
      let bound = !commentBoundRef
      let nextStart = match rest
        (Piece s2 _ _ _ _) :: _ => if s2 > 0 then s2 else bound
        [] => bound
      let claim = not !noClaimRef
      let leading = if claim && s > 0 then popBefore s else []
      let firstLine = match leading
        c :: _ => pcLine c
        [] => s
      let blankBefore = prevEnd > 0 && s > 0 && firstLine - prevEnd >= 2
      let leadDoc = leadingCommentsDoc leading s
      -- The trailing comment is claimed BEFORE the piece's own sub-documents are
      -- built, so the OUTERMOST unit ending on that line owns it (an inner
      -- operand would otherwise put it inside a closing bracket) — and only when
      -- nothing else starts on that line after the piece, so the LAST unit on the
      -- line owns it (a condition never takes its `then` branch's comment).
      let trailing =
        if claim && en > 0 && nextStart > en then popTrailingAt en ec else []
      commentBoundRef := nextStart
      let d = mk ()
      commentBoundRef := bound
      let trailDoc = concatD (map (c => LineComment (pcText c)) trailing)
      let dangling =
        if claim && isLast && s > 0 && nextStart == fst !declBoundRef then
          popDanglingBefore nextStart dangCol
        else
          []
      let dangDoc = concatD (map (c => Cat Hardline (text (pcText c))) dangling)
      let out =
        Cat leadDoc (Cat d (Cat (sepAfter isLast) (Cat trailDoc dangDoc)))
      PieceOut blankBefore out :: go (if en > 0 then en else prevEnd) rest

-- Leading comments, one per line, each followed by a preserved blank line when
-- the source had one between it and what follows.
export
leadingCommentsDoc : List PComment -> Int -> Doc
leadingCommentsDoc [] _ = Nil
leadingCommentsDoc (c :: rest) s =
  let nextLine = match rest
    c2 :: _ => pcLine c2
    [] => s
  let gap = if nextLine - pcEndLine c >= 2 then BlankLine else Nil
  Cat (text (pcText c)) (Cat gap (Cat Hardline (leadingCommentsDoc rest s)))

export
noSep : Bool -> Doc
noSep _ = Nil

-- A lone unit that starts its own line (a branch, a body): the same comment
-- handling as a one-piece sequence.
export
soloDoc : Expr -> (Unit -> Doc) -> Doc
soloDoc e mk = match exprSpan e
  Span s sc en ec => joinLine (pieceDocs noSep [Piece s sc en ec mk])

commaSep : Bool -> Doc
commaSep isLast = if isLast then trailingCommaDoc else text ","

-- Statements / arms: Hardline-separated, blank lines preserved.
export
joinHard : List PieceOut -> Doc
joinHard [] = Nil
joinHard ((PieceOut _ d) :: rest) = Cat d (joinHardRest rest)

joinHardRest : List PieceOut -> Doc
joinHardRest [] = Nil
joinHardRest ((PieceOut blank d) :: rest) =
  Cat
    (if blank then BlankLine else Nil)
    (Cat Hardline (Cat d (joinHardRest rest)))

-- Elements: Line-separated (a space when flat, a newline when broken).
export
joinLine : List PieceOut -> Doc
joinLine [] = Nil
joinLine ((PieceOut _ d) :: rest) =
  Cat d (concatD (map (p => Cat Line (pieceOutDoc p)) rest))

-- Did any piece pick up a comment?  (Decides fill vs. explode.)
export
anyCommented : List Piece -> Bool
anyCommented [] = False
anyCommented ps =
  let lo = (spansOf pieceSpan ps).startLine
  lo > 0 && pendingWithin lo (!commentBoundRef - 1)

pieceSpan : Piece -> Span
pieceSpan (Piece s sc en ec _) = Span s sc en ec

-- Are the lines being printed directly between brackets, where their indentation
-- means nothing?  A block or a separator's body between them has lines of its own.
export
bracketedRef : Ref Bool
bracketedRef = Ref False

export
bracketed : Bool -> (Unit -> a) -> a
bracketed inside mk =
  let saved = !bracketedRef
  bracketedRef := inside
  let made = mk ()
  bracketedRef := saved
  made

-- `open item, item, … close`: one line when it fits; else one item per line
-- with a trailing comma (`forced` = the source carried a trailing comma, which
-- pins the exploded form).
export
delimitedPieces : String -> String -> Bool -> List Piece -> Doc
delimitedPieces open_ close_ _ [] = Cat (text open_) (text close_)
delimitedPieces open_ close_ forced ps =
  let outs = bracketed True (_ => pieceDocs commaSep ps)
  group
    (Cat
      (text open_)
      (Cat
        (nest (Cat (if forced then Hardline else Softline) (joinLine outs)))
        (Cat Softline (text close_))))

-- Like `delimitedPieces`, but the items PACK to the width when the literal does
-- not fit (`[1, 2, 3, …` wrapped at 80).  No trailing comma in the packed form,
-- so the author's choice between packed and one-per-line is exactly whether
-- the source ends the list with a comma.
export
filledDocs : String -> String -> List Doc -> Doc
filledDocs open_ close_ [] = Cat (text open_) (text close_)
filledDocs open_ close_ items =
  group
    (Cat
      (text open_)
      (Cat
        (nest (Cat Softline (Fill False (commaJoinFill items))))
        (Cat Softline (text close_))))

-- Glue a `,` onto every item but the last: the fill's SEPARATOR is whitespace
-- only, so the comma has to travel with the item it follows.
commaJoinFill : List Doc -> List Doc
commaJoinFill [] = []
commaJoinFill [d] = [d]
commaJoinFill (d :: ds) = Cat d (text ",") :: commaJoinFill ds

-- brace-delimited sequence with inner padding (`{ a = 1, b = 2 }`).
export
bracedPieces : String -> Bool -> List Piece -> Doc
bracedPieces open_ _ [] = Cat (text open_) (text "}")
bracedPieces open_ forced ps = bracedAfter (text open_) forced ps

export
bracedAfter : Doc -> Bool -> List Piece -> Doc
bracedAfter openD forced ps =
  let outs = bracketed True (_ => pieceDocs commaSep ps)
  group
    (Cat
      openD
      (Cat
        (nest (Cat (if forced then Hardline else Line) (joinLine outs)))
        (Cat Line (text "}"))))

-- The places of the brackets that follow a trailing comma in the source, sorted.  A
-- literal that ends at one is printed one element to a line.  `medaka fmt` sets them from
-- what the parser recorded (`recordTrailingComma`).
trailingCommasRef : Ref (Array (Int, Int))
trailingCommasRef = Ref (arrayFromList [])

export
setTrailingCommas : List (Int, Int) -> Unit
setTrailingCommas cs = trailingCommasRef := arrayFromList (sortBy cmpPos cs)

-- Set while the hole of an interpolated string is printed: its text stays on the
-- string's line, so no trailing comma explodes a literal there.
export
inHoleRef : Ref Bool
inHoleRef = Ref False

-- Does the literal at `loc` (its own ELoc) end with a source trailing comma?
export
literalForced : Option Loc -> Bool
literalForced (Some (Loc _ _ _ el ec)) =
  let arr = !trailingCommasRef
  let i = posLowerBound arr el ec
  not !inHoleRef && i < arrayLength arr && arr[i] == (el, ec)
literalForced None = False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Expr" false))))
(DUse false (UseGroup ("list") ((mem "sortBy" false))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false))))
(DUse false (UseGroup ("tools" "printer_comments") ((mem "PComment" false) (mem "pcLine" false) (mem "pcText" false) (mem "pcEndLine" false) (mem "commentBoundRef" false) (mem "declBoundRef" false) (mem "popBefore" false) (mem "popTrailingAt" false) (mem "popDanglingBefore" false) (mem "noClaimRef" false) (mem "pendingWithin" false))))
(DUse false (UseGroup ("tools" "printer_doc") ((mem "Doc" true) (mem "text" false) (mem "group" false) (mem "trailingCommaDoc" false) (mem "nest" false) (mem "concatD" false))))
(DUse false (UseGroup ("tools" "printer_spans") ((mem "Span" true) (mem "spansOf" false) (mem "exprSpan" false) (mem "cmpPos" false) (mem "posLowerBound" false))))
(DData Public "Piece" () ((variant "Piece" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyFun (TyCon "Unit") (TyCon "Doc"))))) ())
(DData Private "PieceOut" () ((variant "PieceOut" (ConPos (TyCon "Bool") (TyCon "Doc")))) ())
(DTypeSig true "pieceOutDoc" (TyFun (TyCon "PieceOut") (TyCon "Doc")))
(DFunDef false "pieceOutDoc" ((PCon "PieceOut" PWild (PVar "d"))) (EVar "d"))
(DTypeSig true "pieceDocs" (TyFun (TyFun (TyCon "Bool") (TyCon "Doc")) (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyApp (TyCon "List") (TyCon "PieceOut")))))
(DFunDef false "pieceDocs" ((PVar "sepAfter") (PVar "ps")) (EBlock (DoLet false false (PTuple (PVar "bound") (PVar "bracketed")) (EUnOp "!" (EVar "declBoundRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "declBoundRef")) (ETuple (EVar "bound") (EVar "False")))) (DoLet false false (PVar "deeper") (EIf (EVar "bracketed") (ELit (LInt 0)) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pieceDocsGo") (EVar "sepAfter")) (EBinOp "+" (EApp (EVar "firstPieceCol") (EVar "ps")) (EVar "deeper"))) (ELit (LInt 0))) (EVar "ps")))))
(DTypeSig true "pieceDocsHard" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyApp (TyCon "List") (TyCon "PieceOut"))))
(DFunDef false "pieceDocsHard" ((PVar "ps")) (EApp (EApp (EVar "bracketed") (EVar "False")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "pieceDocsGo") (EVar "noSep")) (EApp (EVar "firstPieceCol") (EVar "ps"))) (ELit (LInt 0))) (EVar "ps")))))
(DTypeSig false "firstPieceCol" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Int")))
(DFunDef false "firstPieceCol" ((PCons (PCon "Piece" PWild (PVar "sc") PWild PWild PWild) PWild)) (EVar "sc"))
(DFunDef false "firstPieceCol" ((PList)) (ELit (LInt 0)))
(DTypeSig false "pieceDocsGo" (TyFun (TyFun (TyCon "Bool") (TyCon "Doc")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyApp (TyCon "List") (TyCon "PieceOut")))))))
(DFunDef false "pieceDocsGo" ((PVar "sepAfter") (PVar "dangCol") (PVar "prevEnd0") (PVar "pieces")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "prevEnd") (PCons (PCon "Piece" (PVar "s") (PVar "_sc") (PVar "en") (PVar "ec") (PVar "mk")) (PVar "rest"))) (EBlock (DoLet false false (PVar "isLast") (EApp (EVar "isEmptyL") (EVar "rest"))) (DoLet false false (PVar "bound") (EUnOp "!" (EVar "commentBoundRef"))) (DoLet false false (PVar "nextStart") (EMatch (EVar "rest") (arm (PCons (PCon "Piece" (PVar "s2") PWild PWild PWild PWild) PWild) () (EIf (EBinOp ">" (EVar "s2") (ELit (LInt 0))) (EVar "s2") (EVar "bound"))) (arm (PList) () (EVar "bound")))) (DoLet false false (PVar "claim") (EApp (EVar "not") (EUnOp "!" (EVar "noClaimRef")))) (DoLet false false (PVar "leading") (EIf (EBinOp "&&" (EVar "claim") (EBinOp ">" (EVar "s") (ELit (LInt 0)))) (EApp (EVar "popBefore") (EVar "s")) (EListLit))) (DoLet false false (PVar "firstLine") (EMatch (EVar "leading") (arm (PCons (PVar "c") PWild) () (EApp (EVar "pcLine") (EVar "c"))) (arm (PList) () (EVar "s")))) (DoLet false false (PVar "blankBefore") (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "prevEnd") (ELit (LInt 0))) (EBinOp ">" (EVar "s") (ELit (LInt 0)))) (EBinOp ">=" (EBinOp "-" (EVar "firstLine") (EVar "prevEnd")) (ELit (LInt 2))))) (DoLet false false (PVar "leadDoc") (EApp (EApp (EVar "leadingCommentsDoc") (EVar "leading")) (EVar "s"))) (DoLet false false (PVar "trailing") (EIf (EBinOp "&&" (EBinOp "&&" (EVar "claim") (EBinOp ">" (EVar "en") (ELit (LInt 0)))) (EBinOp ">" (EVar "nextStart") (EVar "en"))) (EApp (EApp (EVar "popTrailingAt") (EVar "en")) (EVar "ec")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "nextStart"))) (DoLet false false (PVar "d") (EApp (EVar "mk") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "bound"))) (DoLet false false (PVar "trailDoc") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EVar "LineComment") (EApp (EVar "pcText") (EVar "c"))))) (EVar "trailing")))) (DoLet false false (PVar "dangling") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EVar "claim") (EVar "isLast")) (EBinOp ">" (EVar "s") (ELit (LInt 0)))) (EBinOp "==" (EVar "nextStart") (EApp (EVar "fst") (EUnOp "!" (EVar "declBoundRef"))))) (EApp (EApp (EVar "popDanglingBefore") (EVar "nextStart")) (EVar "dangCol")) (EListLit))) (DoLet false false (PVar "dangDoc") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (EApp (EVar "pcText") (EVar "c")))))) (EVar "dangling")))) (DoLet false false (PVar "out") (EApp (EApp (EVar "Cat") (EVar "leadDoc")) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EApp (EVar "Cat") (EApp (EVar "sepAfter") (EVar "isLast"))) (EApp (EApp (EVar "Cat") (EVar "trailDoc")) (EVar "dangDoc")))))) (DoExpr (EBinOp "::" (EApp (EApp (EVar "PieceOut") (EVar "blankBefore")) (EVar "out")) (EApp (EApp (EVar "go") (EIf (EBinOp ">" (EVar "en") (ELit (LInt 0))) (EVar "en") (EVar "prevEnd"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "prevEnd0")) (EVar "pieces"))))
(DTypeSig true "leadingCommentsDoc" (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyFun (TyCon "Int") (TyCon "Doc"))))
(DFunDef false "leadingCommentsDoc" ((PList) PWild) (EVar "Nil"))
(DFunDef false "leadingCommentsDoc" ((PCons (PVar "c") (PVar "rest")) (PVar "s")) (EBlock (DoLet false false (PVar "nextLine") (EMatch (EVar "rest") (arm (PCons (PVar "c2") PWild) () (EApp (EVar "pcLine") (EVar "c2"))) (arm (PList) () (EVar "s")))) (DoLet false false (PVar "gap") (EIf (EBinOp ">=" (EBinOp "-" (EVar "nextLine") (EApp (EVar "pcEndLine") (EVar "c"))) (ELit (LInt 2))) (EVar "BlankLine") (EVar "Nil"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EVar "pcText") (EVar "c")))) (EApp (EApp (EVar "Cat") (EVar "gap")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "leadingCommentsDoc") (EVar "rest")) (EVar "s"))))))))
(DTypeSig true "noSep" (TyFun (TyCon "Bool") (TyCon "Doc")))
(DFunDef false "noSep" (PWild) (EVar "Nil"))
(DTypeSig true "soloDoc" (TyFun (TyCon "Expr") (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "soloDoc" ((PVar "e") (PVar "mk")) (EMatch (EApp (EVar "exprSpan") (EVar "e")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EVar "joinLine") (EApp (EApp (EVar "pieceDocs") (EVar "noSep")) (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (EVar "mk"))))))))
(DTypeSig false "commaSep" (TyFun (TyCon "Bool") (TyCon "Doc")))
(DFunDef false "commaSep" ((PVar "isLast")) (EIf (EVar "isLast") (EVar "trailingCommaDoc") (EApp (EVar "text") (ELit (LString ",")))))
(DTypeSig true "joinHard" (TyFun (TyApp (TyCon "List") (TyCon "PieceOut")) (TyCon "Doc")))
(DFunDef false "joinHard" ((PList)) (EVar "Nil"))
(DFunDef false "joinHard" ((PCons (PCon "PieceOut" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "joinHardRest") (EVar "rest"))))
(DTypeSig false "joinHardRest" (TyFun (TyApp (TyCon "List") (TyCon "PieceOut")) (TyCon "Doc")))
(DFunDef false "joinHardRest" ((PList)) (EVar "Nil"))
(DFunDef false "joinHardRest" ((PCons (PCon "PieceOut" (PVar "blank") (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "Cat") (EIf (EVar "blank") (EVar "BlankLine") (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "joinHardRest") (EVar "rest"))))))
(DTypeSig true "joinLine" (TyFun (TyApp (TyCon "List") (TyCon "PieceOut")) (TyCon "Doc")))
(DFunDef false "joinLine" ((PList)) (EVar "Nil"))
(DFunDef false "joinLine" ((PCons (PCon "PieceOut" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "pieceOutDoc") (EVar "p"))))) (EVar "rest")))))
(DTypeSig true "anyCommented" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Bool")))
(DFunDef false "anyCommented" ((PList)) (EVar "False"))
(DFunDef false "anyCommented" ((PVar "ps")) (EBlock (DoLet false false (PVar "lo") (EFieldAccess (EApp (EApp (EVar "spansOf") (EVar "pieceSpan")) (EVar "ps")) "startLine")) (DoExpr (EBinOp "&&" (EBinOp ">" (EVar "lo") (ELit (LInt 0))) (EApp (EApp (EVar "pendingWithin") (EVar "lo")) (EBinOp "-" (EUnOp "!" (EVar "commentBoundRef")) (ELit (LInt 1))))))))
(DTypeSig false "pieceSpan" (TyFun (TyCon "Piece") (TyCon "Span")))
(DFunDef false "pieceSpan" ((PCon "Piece" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec") PWild)) (EApp (EApp (EApp (EApp (EVar "Span") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")))
(DTypeSig true "bracketedRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "bracketedRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "bracketed" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyVar "a"))))
(DFunDef false "bracketed" ((PVar "inside") (PVar "mk")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "bracketedRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "bracketedRef")) (EVar "inside"))) (DoLet false false (PVar "made") (EApp (EVar "mk") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "bracketedRef")) (EVar "saved"))) (DoExpr (EVar "made"))))
(DTypeSig true "delimitedPieces" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc"))))))
(DFunDef false "delimitedPieces" ((PVar "open_") (PVar "close_") PWild (PList)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EVar "text") (EVar "close_"))))
(DFunDef false "delimitedPieces" ((PVar "open_") (PVar "close_") (PVar "forced") (PVar "ps")) (EBlock (DoLet false false (PVar "outs") (EApp (EApp (EVar "bracketed") (EVar "True")) (ELam (PWild) (EApp (EApp (EVar "pieceDocs") (EVar "commaSep")) (EVar "ps"))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EApp (EVar "Cat") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EIf (EVar "forced") (EVar "Hardline") (EVar "Softline"))) (EApp (EVar "joinLine") (EVar "outs"))))) (EApp (EApp (EVar "Cat") (EVar "Softline")) (EApp (EVar "text") (EVar "close_")))))))))
(DTypeSig true "filledDocs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc")))))
(DFunDef false "filledDocs" ((PVar "open_") (PVar "close_") (PList)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EVar "text") (EVar "close_"))))
(DFunDef false "filledDocs" ((PVar "open_") (PVar "close_") (PVar "items")) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EApp (EVar "Cat") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Softline")) (EApp (EApp (EVar "Fill") (EVar "False")) (EApp (EVar "commaJoinFill") (EVar "items")))))) (EApp (EApp (EVar "Cat") (EVar "Softline")) (EApp (EVar "text") (EVar "close_")))))))
(DTypeSig false "commaJoinFill" (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyApp (TyCon "List") (TyCon "Doc"))))
(DFunDef false "commaJoinFill" ((PList)) (EListLit))
(DFunDef false "commaJoinFill" ((PList (PVar "d"))) (EListLit (EVar "d")))
(DFunDef false "commaJoinFill" ((PCons (PVar "d") (PVar "ds"))) (EBinOp "::" (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ",")))) (EApp (EVar "commaJoinFill") (EVar "ds"))))
(DTypeSig true "bracedPieces" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc")))))
(DFunDef false "bracedPieces" ((PVar "open_") PWild (PList)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EVar "text") (ELit (LString "}")))))
(DFunDef false "bracedPieces" ((PVar "open_") (PVar "forced") (PVar "ps")) (EApp (EApp (EApp (EVar "bracedAfter") (EApp (EVar "text") (EVar "open_"))) (EVar "forced")) (EVar "ps")))
(DTypeSig true "bracedAfter" (TyFun (TyCon "Doc") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc")))))
(DFunDef false "bracedAfter" ((PVar "openD") (PVar "forced") (PVar "ps")) (EBlock (DoLet false false (PVar "outs") (EApp (EApp (EVar "bracketed") (EVar "True")) (ELam (PWild) (EApp (EApp (EVar "pieceDocs") (EVar "commaSep")) (EVar "ps"))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EVar "openD")) (EApp (EApp (EVar "Cat") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EIf (EVar "forced") (EVar "Hardline") (EVar "Line"))) (EApp (EVar "joinLine") (EVar "outs"))))) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "text") (ELit (LString "}"))))))))))
(DTypeSig false "trailingCommasRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "trailingCommasRef" () (EApp (EVar "Ref") (EApp (EVar "arrayFromList") (EListLit))))
(DTypeSig true "setTrailingCommas" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Unit")))
(DFunDef false "setTrailingCommas" ((PVar "cs")) (EApp (EApp (EVar "$setRef") (EVar "trailingCommasRef")) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "sortBy") (EVar "cmpPos")) (EVar "cs")))))
(DTypeSig true "inHoleRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "inHoleRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "literalForced" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool")))
(DFunDef false "literalForced" ((PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")))) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "trailingCommasRef"))) (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "posLowerBound") (EVar "arr")) (EVar "el")) (EVar "ec"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EUnOp "!" (EVar "inHoleRef"))) (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr")))) (EBinOp "==" (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i")) (ETuple (EVar "el") (EVar "ec")))))))
(DFunDef false "literalForced" ((PCon "None")) (EVar "False"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true) (mem "Expr" false))))
(DUse false (UseGroup ("list") ((mem "sortBy" false))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false))))
(DUse false (UseGroup ("tools" "printer_comments") ((mem "PComment" false) (mem "pcLine" false) (mem "pcText" false) (mem "pcEndLine" false) (mem "commentBoundRef" false) (mem "declBoundRef" false) (mem "popBefore" false) (mem "popTrailingAt" false) (mem "popDanglingBefore" false) (mem "noClaimRef" false) (mem "pendingWithin" false))))
(DUse false (UseGroup ("tools" "printer_doc") ((mem "Doc" true) (mem "text" false) (mem "group" false) (mem "trailingCommaDoc" false) (mem "nest" false) (mem "concatD" false))))
(DUse false (UseGroup ("tools" "printer_spans") ((mem "Span" true) (mem "spansOf" false) (mem "exprSpan" false) (mem "cmpPos" false) (mem "posLowerBound" false))))
(DData Public "Piece" () ((variant "Piece" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyFun (TyCon "Unit") (TyCon "Doc"))))) ())
(DData Private "PieceOut" () ((variant "PieceOut" (ConPos (TyCon "Bool") (TyCon "Doc")))) ())
(DTypeSig true "pieceOutDoc" (TyFun (TyCon "PieceOut") (TyCon "Doc")))
(DFunDef false "pieceOutDoc" ((PCon "PieceOut" PWild (PVar "d"))) (EVar "d"))
(DTypeSig true "pieceDocs" (TyFun (TyFun (TyCon "Bool") (TyCon "Doc")) (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyApp (TyCon "List") (TyCon "PieceOut")))))
(DFunDef false "pieceDocs" ((PVar "sepAfter") (PVar "ps")) (EBlock (DoLet false false (PTuple (PVar "bound") (PVar "bracketed")) (EUnOp "!" (EVar "declBoundRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "declBoundRef")) (ETuple (EVar "bound") (EVar "False")))) (DoLet false false (PVar "deeper") (EIf (EVar "bracketed") (ELit (LInt 0)) (ELit (LInt 1)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "pieceDocsGo") (EVar "sepAfter")) (EBinOp "+" (EApp (EVar "firstPieceCol") (EVar "ps")) (EVar "deeper"))) (ELit (LInt 0))) (EVar "ps")))))
(DTypeSig true "pieceDocsHard" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyApp (TyCon "List") (TyCon "PieceOut"))))
(DFunDef false "pieceDocsHard" ((PVar "ps")) (EApp (EApp (EVar "bracketed") (EVar "False")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "pieceDocsGo") (EVar "noSep")) (EApp (EVar "firstPieceCol") (EVar "ps"))) (ELit (LInt 0))) (EVar "ps")))))
(DTypeSig false "firstPieceCol" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Int")))
(DFunDef false "firstPieceCol" ((PCons (PCon "Piece" PWild (PVar "sc") PWild PWild PWild) PWild)) (EVar "sc"))
(DFunDef false "firstPieceCol" ((PList)) (ELit (LInt 0)))
(DTypeSig false "pieceDocsGo" (TyFun (TyFun (TyCon "Bool") (TyCon "Doc")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyApp (TyCon "List") (TyCon "PieceOut")))))))
(DFunDef false "pieceDocsGo" ((PVar "sepAfter") (PVar "dangCol") (PVar "prevEnd0") (PVar "pieces")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "prevEnd") (PCons (PCon "Piece" (PVar "s") (PVar "_sc") (PVar "en") (PVar "ec") (PVar "mk")) (PVar "rest"))) (EBlock (DoLet false false (PVar "isLast") (EApp (EVar "isEmptyL") (EVar "rest"))) (DoLet false false (PVar "bound") (EUnOp "!" (EVar "commentBoundRef"))) (DoLet false false (PVar "nextStart") (EMatch (EVar "rest") (arm (PCons (PCon "Piece" (PVar "s2") PWild PWild PWild PWild) PWild) () (EIf (EBinOp ">" (EVar "s2") (ELit (LInt 0))) (EVar "s2") (EVar "bound"))) (arm (PList) () (EVar "bound")))) (DoLet false false (PVar "claim") (EApp (EVar "not") (EUnOp "!" (EVar "noClaimRef")))) (DoLet false false (PVar "leading") (EIf (EBinOp "&&" (EVar "claim") (EBinOp ">" (EVar "s") (ELit (LInt 0)))) (EApp (EVar "popBefore") (EVar "s")) (EListLit))) (DoLet false false (PVar "firstLine") (EMatch (EVar "leading") (arm (PCons (PVar "c") PWild) () (EApp (EVar "pcLine") (EVar "c"))) (arm (PList) () (EVar "s")))) (DoLet false false (PVar "blankBefore") (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "prevEnd") (ELit (LInt 0))) (EBinOp ">" (EVar "s") (ELit (LInt 0)))) (EBinOp ">=" (EBinOp "-" (EVar "firstLine") (EVar "prevEnd")) (ELit (LInt 2))))) (DoLet false false (PVar "leadDoc") (EApp (EApp (EVar "leadingCommentsDoc") (EVar "leading")) (EVar "s"))) (DoLet false false (PVar "trailing") (EIf (EBinOp "&&" (EBinOp "&&" (EVar "claim") (EBinOp ">" (EVar "en") (ELit (LInt 0)))) (EBinOp ">" (EVar "nextStart") (EVar "en"))) (EApp (EApp (EVar "popTrailingAt") (EVar "en")) (EVar "ec")) (EListLit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "nextStart"))) (DoLet false false (PVar "d") (EApp (EVar "mk") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "bound"))) (DoLet false false (PVar "trailDoc") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EVar "LineComment") (EApp (EVar "pcText") (EVar "c"))))) (EVar "trailing")))) (DoLet false false (PVar "dangling") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EVar "claim") (EVar "isLast")) (EBinOp ">" (EVar "s") (ELit (LInt 0)))) (EBinOp "==" (EVar "nextStart") (EApp (EVar "fst") (EUnOp "!" (EVar "declBoundRef"))))) (EApp (EApp (EVar "popDanglingBefore") (EVar "nextStart")) (EVar "dangCol")) (EListLit))) (DoLet false false (PVar "dangDoc") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (EApp (EVar "pcText") (EVar "c")))))) (EVar "dangling")))) (DoLet false false (PVar "out") (EApp (EApp (EVar "Cat") (EVar "leadDoc")) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EApp (EVar "Cat") (EApp (EVar "sepAfter") (EVar "isLast"))) (EApp (EApp (EVar "Cat") (EVar "trailDoc")) (EVar "dangDoc")))))) (DoExpr (EBinOp "::" (EApp (EApp (EVar "PieceOut") (EVar "blankBefore")) (EVar "out")) (EApp (EApp (EVar "go") (EIf (EBinOp ">" (EVar "en") (ELit (LInt 0))) (EVar "en") (EVar "prevEnd"))) (EVar "rest")))))))) (EApp (EApp (EVar "go") (EVar "prevEnd0")) (EVar "pieces"))))
(DTypeSig true "leadingCommentsDoc" (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyFun (TyCon "Int") (TyCon "Doc"))))
(DFunDef false "leadingCommentsDoc" ((PList) PWild) (EVar "Nil"))
(DFunDef false "leadingCommentsDoc" ((PCons (PVar "c") (PVar "rest")) (PVar "s")) (EBlock (DoLet false false (PVar "nextLine") (EMatch (EVar "rest") (arm (PCons (PVar "c2") PWild) () (EApp (EVar "pcLine") (EVar "c2"))) (arm (PList) () (EVar "s")))) (DoLet false false (PVar "gap") (EIf (EBinOp ">=" (EBinOp "-" (EVar "nextLine") (EApp (EVar "pcEndLine") (EVar "c"))) (ELit (LInt 2))) (EVar "BlankLine") (EVar "Nil"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EVar "pcText") (EVar "c")))) (EApp (EApp (EVar "Cat") (EVar "gap")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "leadingCommentsDoc") (EVar "rest")) (EVar "s"))))))))
(DTypeSig true "noSep" (TyFun (TyCon "Bool") (TyCon "Doc")))
(DFunDef false "noSep" (PWild) (EVar "Nil"))
(DTypeSig true "soloDoc" (TyFun (TyCon "Expr") (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "soloDoc" ((PVar "e") (PVar "mk")) (EMatch (EApp (EVar "exprSpan") (EVar "e")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EVar "joinLine") (EApp (EApp (EVar "pieceDocs") (EVar "noSep")) (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (EVar "mk"))))))))
(DTypeSig false "commaSep" (TyFun (TyCon "Bool") (TyCon "Doc")))
(DFunDef false "commaSep" ((PVar "isLast")) (EIf (EVar "isLast") (EVar "trailingCommaDoc") (EApp (EVar "text") (ELit (LString ",")))))
(DTypeSig true "joinHard" (TyFun (TyApp (TyCon "List") (TyCon "PieceOut")) (TyCon "Doc")))
(DFunDef false "joinHard" ((PList)) (EVar "Nil"))
(DFunDef false "joinHard" ((PCons (PCon "PieceOut" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "joinHardRest") (EVar "rest"))))
(DTypeSig false "joinHardRest" (TyFun (TyApp (TyCon "List") (TyCon "PieceOut")) (TyCon "Doc")))
(DFunDef false "joinHardRest" ((PList)) (EVar "Nil"))
(DFunDef false "joinHardRest" ((PCons (PCon "PieceOut" (PVar "blank") (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "Cat") (EIf (EVar "blank") (EVar "BlankLine") (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "joinHardRest") (EVar "rest"))))))
(DTypeSig true "joinLine" (TyFun (TyApp (TyCon "List") (TyCon "PieceOut")) (TyCon "Doc")))
(DFunDef false "joinLine" ((PList)) (EVar "Nil"))
(DFunDef false "joinLine" ((PCons (PCon "PieceOut" PWild (PVar "d")) (PVar "rest"))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "pieceOutDoc") (EVar "p"))))) (EVar "rest")))))
(DTypeSig true "anyCommented" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Bool")))
(DFunDef false "anyCommented" ((PList)) (EVar "False"))
(DFunDef false "anyCommented" ((PVar "ps")) (EBlock (DoLet false false (PVar "lo") (EFieldAccess (EApp (EApp (EVar "spansOf") (EVar "pieceSpan")) (EVar "ps")) "startLine")) (DoExpr (EBinOp "&&" (EBinOp ">" (EVar "lo") (ELit (LInt 0))) (EApp (EApp (EVar "pendingWithin") (EVar "lo")) (EBinOp "-" (EUnOp "!" (EVar "commentBoundRef")) (ELit (LInt 1))))))))
(DTypeSig false "pieceSpan" (TyFun (TyCon "Piece") (TyCon "Span")))
(DFunDef false "pieceSpan" ((PCon "Piece" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec") PWild)) (EApp (EApp (EApp (EApp (EVar "Span") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")))
(DTypeSig true "bracketedRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "bracketedRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "bracketed" (TyFun (TyCon "Bool") (TyFun (TyFun (TyCon "Unit") (TyVar "a")) (TyVar "a"))))
(DFunDef false "bracketed" ((PVar "inside") (PVar "mk")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "bracketedRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "bracketedRef")) (EVar "inside"))) (DoLet false false (PVar "made") (EApp (EVar "mk") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "bracketedRef")) (EVar "saved"))) (DoExpr (EVar "made"))))
(DTypeSig true "delimitedPieces" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc"))))))
(DFunDef false "delimitedPieces" ((PVar "open_") (PVar "close_") PWild (PList)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EVar "text") (EVar "close_"))))
(DFunDef false "delimitedPieces" ((PVar "open_") (PVar "close_") (PVar "forced") (PVar "ps")) (EBlock (DoLet false false (PVar "outs") (EApp (EApp (EVar "bracketed") (EVar "True")) (ELam (PWild) (EApp (EApp (EVar "pieceDocs") (EVar "commaSep")) (EVar "ps"))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EApp (EVar "Cat") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EIf (EVar "forced") (EVar "Hardline") (EVar "Softline"))) (EApp (EVar "joinLine") (EVar "outs"))))) (EApp (EApp (EVar "Cat") (EVar "Softline")) (EApp (EVar "text") (EVar "close_")))))))))
(DTypeSig true "filledDocs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc")))))
(DFunDef false "filledDocs" ((PVar "open_") (PVar "close_") (PList)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EVar "text") (EVar "close_"))))
(DFunDef false "filledDocs" ((PVar "open_") (PVar "close_") (PVar "items")) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EApp (EVar "Cat") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Softline")) (EApp (EApp (EVar "Fill") (EVar "False")) (EApp (EVar "commaJoinFill") (EVar "items")))))) (EApp (EApp (EVar "Cat") (EVar "Softline")) (EApp (EVar "text") (EVar "close_")))))))
(DTypeSig false "commaJoinFill" (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyApp (TyCon "List") (TyCon "Doc"))))
(DFunDef false "commaJoinFill" ((PList)) (EListLit))
(DFunDef false "commaJoinFill" ((PList (PVar "d"))) (EListLit (EVar "d")))
(DFunDef false "commaJoinFill" ((PCons (PVar "d") (PVar "ds"))) (EBinOp "::" (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ",")))) (EApp (EVar "commaJoinFill") (EVar "ds"))))
(DTypeSig true "bracedPieces" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc")))))
(DFunDef false "bracedPieces" ((PVar "open_") PWild (PList)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "open_"))) (EApp (EVar "text") (ELit (LString "}")))))
(DFunDef false "bracedPieces" ((PVar "open_") (PVar "forced") (PVar "ps")) (EApp (EApp (EApp (EVar "bracedAfter") (EApp (EVar "text") (EVar "open_"))) (EVar "forced")) (EVar "ps")))
(DTypeSig true "bracedAfter" (TyFun (TyCon "Doc") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc")))))
(DFunDef false "bracedAfter" ((PVar "openD") (PVar "forced") (PVar "ps")) (EBlock (DoLet false false (PVar "outs") (EApp (EApp (EVar "bracketed") (EVar "True")) (ELam (PWild) (EApp (EApp (EVar "pieceDocs") (EVar "commaSep")) (EVar "ps"))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EVar "openD")) (EApp (EApp (EVar "Cat") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EIf (EVar "forced") (EVar "Hardline") (EVar "Line"))) (EApp (EVar "joinLine") (EVar "outs"))))) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EVar "text") (ELit (LString "}"))))))))))
(DTypeSig false "trailingCommasRef" (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "trailingCommasRef" () (EApp (EVar "Ref") (EApp (EVar "arrayFromList") (EListLit))))
(DTypeSig true "setTrailingCommas" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Unit")))
(DFunDef false "setTrailingCommas" ((PVar "cs")) (EApp (EApp (EVar "$setRef") (EVar "trailingCommasRef")) (EApp (EVar "arrayFromList") (EApp (EApp (EVar "sortBy") (EVar "cmpPos")) (EVar "cs")))))
(DTypeSig true "inHoleRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "inHoleRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "literalForced" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyCon "Bool")))
(DFunDef false "literalForced" ((PCon "Some" (PCon "Loc" PWild PWild PWild (PVar "el") (PVar "ec")))) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "trailingCommasRef"))) (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "posLowerBound") (EVar "arr")) (EVar "el")) (EVar "ec"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EUnOp "!" (EVar "inHoleRef"))) (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "arr")))) (EBinOp "==" (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i")) (ETuple (EVar "el") (EVar "ec")))))))
(DFunDef false "literalForced" ((PCon "None")) (EVar "False"))
