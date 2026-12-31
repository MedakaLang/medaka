# META
source_lines=985
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/printer_expr.mdk — an expression as source, with the blocks, arms, guards and
-- bindings in it.  They nest in each other, so they are one recursion.
--
-- The layout policy, wherever an expression can appear:
--   1. a construct stays on one line when it fits the width;
--   2. a `binder = body` / `pat => body` / `let x = body` / `r := body` that
--      does not fit breaks after the separator and hangs the body one indent
--      step below it, except that a bracketed body (list, tuple, record) or an
--      application whose last argument is self-indenting (a lambda, a block,
--      a literal) keeps its opener on the separator line and breaks inside;
--   3. a body that still does not fit breaks its outermost group: an operator
--      chain puts one operand per line with the operator leading; an
--      application puts one argument per line; a collection explodes; an
--      `if` ladders `then`/`else`; a signature puts one arrow per line;
--   4. inner groups stay flat while they fit, so the reader sees the largest
--      structure first.
-- Indentation is 2 spaces per step, always a multiple of 2; no alignment.

import frontend.ast.{
  stripLocE, Loc, Ty, Pat(..), Guard(..), Arm(..), DoStmt(..), InterpPart(..),
  GuardArm(..), FieldAssign(..), Section(..), FunClause(..), LetBind(..),
  Expr(..)
}
import list.{last, zipWith}
import support.char.{hiddenInSource}
import support.util.{u64HalvesHex, isNonEmptyL, initList}
import tools.printer_comments.{
  pcText, popBefore, popTrailingAt, withBound, withinBrackets, noClaimRef,
  noClaimDoc, pendingWithin
}
import tools.printer_doc.{
  Doc(..), text, group, nest, sepBy, concatD, indentBlock, hangInline, flatDoc,
  renderFlat, docHasHardline
}
import tools.printer_literals.{escSChars, printLit}
import tools.printer_patterns.{
  printPat, printPatAtom, lamParamsDoc, printPatNoBareOr, printPatListElem,
  printPatArm
}
import tools.printer_pieces.{
  Piece(..), pieceOutDoc, pieceDocs, pieceDocsHard, leadingCommentsDoc, noSep,
  soloDoc, joinHard, joinLine, anyCommented, bracketedRef, bracketed,
  delimitedPieces, filledDocs, bracedPieces, bracedAfter, inHoleRef,
  literalForced
}
import tools.printer_precedence.{
  precTop, precAssign, precPipe, precInfix, precApp, precUnary, precPostfix,
  precAtom, binopPrec, isRightAssoc, exprPrec
}
import tools.printer_shapes.{
  isKeywordBlock, ifLetParts, isBareBlock, isGuardsBody, isUnitLit,
  isDelimitedBody, appHugsLast, isFillable, startsWithMinus, endsWithBrace,
  dottedAssigns, looserThanPipe, letBinderNeedsParens, letAnnotRhs,
  endsIndentedWhenBroken, unwrapLams, danglesElse, hugsPerLineLiteral,
  endsInLayoutBlock, topOp, collectChain, argBefore, ctorArgNeedsParens,
  isTightDerefArg, isTightNegLitArg, headIsNumericHead, collectApp, guardArmsOf
}
import tools.printer_spans.{
  Span(..), exprSpan, kvSpan, clauseSpan, armSpan, guardArmSpan, stmtSpan,
  unitStartAt
}
import tools.printer_types.{printType}

exprPiece : Expr -> Piece
exprPiece e = match exprSpan e
  Span s sc en ec => Piece s sc en ec (_ => printExpr precTop e)

-- `[…]` / `[|…|]`: exploded when the source pins it with a trailing comma;
-- packed when every element is an atom; else one element per line when broken.
collectionDoc : String -> String -> Option Loc -> List Expr -> Doc
collectionDoc open_ close_ loc es =
  let forced = literalForced loc
  let ps = map exprPiece es
  if not forced && isFillable es && not (anyCommented ps) then
    filledDocs open_ close_ (map (e => printExpr precTop e) es)
  else
    delimitedPieces open_ close_ forced ps

export
printExpr : Int -> Expr -> Doc
printExpr minPrec e =
  if exprPrec e < minPrec then parenDoc e else printExprRaw None e

-- An expression in parentheses of its own.
parenDoc : Expr -> Doc
parenDoc e =
  let d = match ifLetParts e
    Some parts => group (ifLetDoc parts)
    None => printExprRaw None e
  Cat (text "(") (Cat d (text ")"))

-- Parentheses that are written only where the document breaks over lines.
bracketedWhenBroken : Doc -> Doc
bracketedWhenBroken d =
  group (Cat (FlatAlt (text "(") Nil) (Cat d (FlatAlt (text ")") Nil)))

doKeyword : Bool -> String
doKeyword True = "defer"
doKeyword False = "do"

-- An expression without parentheses of its own.  [loc] is the outermost `ELoc` seen on
-- the way down: a literal's span, which tells whether its source ends in a comma.
printExprRaw : Option Loc -> Expr -> Doc
printExprRaw _ (ELit l) = printLit l
-- A number is printed as it was written, so its radix and separators survive
-- (`0xD800`, `1_000`); a synthesized one has no lexeme.
printExprRaw _ (ENumLit n _ lx) = text (if lx == "" then intToString n else lx)
printExprRaw _ (EWideLit hi lo _ lx) =
  text (if lx == "" then "0x" ++ u64HalvesHex hi lo else lx)
printExprRaw _ (EVar n) = text n
printExprRaw _ (ERef n _) = text n
printExprRaw _ (EMethodRef n) = text n
printExprRaw _ (EDictApp n) = text n
printExprRaw _ (EApp f x) = printAppSpine (EApp f x)
printExprRaw _ (ELam pats body) = Cat (lamParamsDoc pats) (sepBody " =>" body)
printExprRaw _ (e@(ELet _ isf pat rhs e2)) = match letBlockPieces e
  Some pieces => printBlockPieces pieces
  None => printELet isf pat rhs e2
printExprRaw _ (e@(ELetGroup bindings body)) = match letBlockPieces e
  Some pieces => printBlockPieces pieces
  None => letRecInDoc bindings body
printExprRaw _ (EIf c t e) = printIf c t e
printExprRaw _ (EBinOp op l r rf) = printBinOp (EBinOp op l r rf)
printExprRaw _ (EUnOp op e _) =
  -- `f !-1` reads as a subtraction from `f`.
  if startsWithMinus e || op == "!" && isTightDerefArg e then
    Cat (text op) (Cat (text "(") (Cat (printExpr precUnary e) (text ")")))
  else
    Cat (text op) (printExpr precUnary e)
printExprRaw _ (EFieldAccess e f _) =
  Cat (printExpr precPostfix e) (Cat (text ".") (text f))
printExprRaw loc (ERecordCreate n _ fs) =
  Cat
    (text n)
    (Cat
      (text " ")
      (bracedPieces "{" (literalForced loc) (map fieldAssignPiece fs)))
printExprRaw loc (ERecordUpdate e fs _) =
  let headD = Cat (text "{ ") (Cat (updateBaseDoc e) (text " |"))
  updatePieces headD loc e fs
printExprRaw loc (EVariantUpdate c _ e fs) =
  let headD =
    Cat (text c) (Cat (text " { ") (Cat (updateBaseDoc e) (text " |")))
  updatePieces headD loc e fs
printExprRaw loc (EArrayLit es) = collectionDoc "[|" "|]" loc es
printExprRaw loc (EListLit es) = collectionDoc "[" "]" loc es
printExprRaw loc (EMapLit n kvs) =
  Cat
    (text n)
    (Cat (text " ") (bracedPieces "{" (literalForced loc) (map mapKvPiece kvs)))
printExprRaw loc (ESetLit n es) =
  Cat
    (text n)
    (Cat
      (text " ")
      (bracedPieces "{" (literalForced loc) (map setElemPiece es)))
printExprRaw loc (ETuple es) =
  delimitedPieces "(" ")" (literalForced loc) (map exprPiece es)
printExprRaw _ (EIndex e i) =
  Cat (indexedDoc e) (Cat (text "[") (Cat (printExpr precTop i) (text "]")))
printExprRaw _ (EMatch sc arms) = match ifLetParts (EMatch sc arms)
  Some parts => bracketedWhenBroken (ifLetDoc parts)
  None => printMatch sc arms
printExprRaw _ (EGuards arms) = printGuardArms arms
printExprRaw _ (ESection (SecBare op _)) =
  Cat (text "(") (Cat (text op) (text ")"))
printExprRaw _ (ESection (SecRight op e _)) =
  Cat
    (text "(")
    (Cat (text op) (Cat (text " ") (Cat (printExpr precTop e) (text ")"))))
printExprRaw _ (ESection (SecLeft e op _)) =
  -- The operand binds as the left operand of `e op _` does.
  let prec = if isRightAssoc op then binopPrec op + 1 else binopPrec op
  Cat
    (text "(")
    (Cat (printExpr prec e) (Cat (text " ") (Cat (text op) (text " _)"))))
printExprRaw _ (EAsPat x e) =
  Cat (text x) (Cat (text "@") (printExpr precAtom e))
printExprRaw _ (EOrPat es) =
  Cat
    (text "(")
    (Cat (sepBy (text " | ") (map (printExpr precTop) es)) (text ")"))
printExprRaw _ (EBlock stmts) = printBlock stmts
printExprRaw _ (EDo d stmts) = Cat (text (doKeyword d)) (printBlock stmts)
-- A lambda, an `if` or a `let` would take the annotation into its last part.
printExprRaw _ (EAnnot e t) =
  Cat (printExpr precAssign e) (Cat (text " : ") (printType t))
printExprRaw _ (EHeadAnnot e _) = printExpr precTop e
printExprRaw _ (EInfix op l r) =
  Cat
    (printExpr (precInfix + 1) l)
    (Cat
      (text " `")
      (Cat (text op) (Cat (text "` ") (printExpr (precInfix + 1) r))))
printExprRaw _ (EStringInterp parts) =
  Cat (text "\"") (Cat (concatD (map interpPartDoc parts)) (text "\""))
printExprRaw _ (ERangeList lo hi incl) =
  Cat
    (text "[")
    (Cat
      (closedBefore lo (printExpr precTop lo))
      (Cat
        (text (if incl then "..=" else ".."))
        (Cat (printExpr precTop hi) (text "]"))))
printExprRaw _ (ERangeArray lo hi incl) =
  Cat
    (text "[|")
    (Cat
      (closedBefore lo (printExpr precTop lo))
      (Cat
        (text (if incl then "..=" else ".."))
        (Cat (printExpr precTop hi) (text "|]"))))
printExprRaw _ (ESlice e lo hi incl) =
  Cat
    (printExpr precPostfix e)
    (Cat
      (text ".[")
      (Cat
        (closedBefore lo (printExpr precTop lo))
        (Cat
          (text (if incl then "..=" else ".."))
          (Cat (printExpr precTop hi) (text "]")))))
-- typed-pipeline-only nodes: print the name / inner transparently.
printExprRaw _ (EVarAt n _) = text n
printExprRaw _ (EMethodAt n _ _) = text n
printExprRaw _ (EDictAt n _ _) = text n
-- ELoc is transparent: print the wrapped expr, remembering the span.
printExprRaw _ (ELoc l e) = printExprRaw (Some l) e
-- Desugar's `do` marker: a native property body is printed after desugaring,
-- so the marker is met here and prints as the lowered expression it wraps.
printExprRaw loc (EDoOrigin _ e) = printExprRaw loc e

-- What an index follows.  A `[` right after a `}` opens a list, not an index.
indexedDoc : Expr -> Doc
indexedDoc e =
  if endsWithBrace e then
    Cat (text "(") (Cat (printExpr precTop e) (text ")"))
  else
    printExpr precPostfix e

-- The base of an update is read as a brace item is (`setElemPiece`), except that an
-- annotation needs no parentheses, and `|` follows it on its last line.
updateBaseDoc : Expr -> Doc
updateBaseDoc e =
  let prec = match stripLocE e
    EAnnot _ _ => precTop
    _ => if looserThanPipe e then precPipe else precTop
  let d = closedBefore e (noClaimDoc (_ => printExpr prec e))
  if docHasHardline d then d else text (renderFlat d)

updatePieces : Doc -> Option Loc -> Expr -> List FieldAssign -> Doc
updatePieces headD loc base fs =
  bracedAfter
    headD
    (literalForced loc)
    (map fieldAssignPiece (dottedAssigns base fs))

fieldAssignPiece : FieldAssign -> Piece
fieldAssignPiece (FieldAssign k v) = match exprSpan v
  Span s sc en ec => match unitStartAt 4 s sc
    (s2, sc2) => Piece s2 sc2 en ec (_ => Cat (text k) (sepBody " =" v))

-- A brace item is read at the `|>` level, where `x => e` is a map entry and
-- `x : T` is not read at all, so a set element that prints as one of the looser
-- forms keeps its parentheses.  A keyword form (`if`, `match`) opens an atom and
-- needs none.
setElemPiece : Expr -> Piece
setElemPiece e = match exprSpan e
  Span s sc en ec =>
    let prec = if looserThanPipe e then precPipe else precTop
    Piece s sc en ec (_ => printExpr prec e)

mapKvPiece : (Expr, Expr) -> Piece
mapKvPiece (k, v) = match kvSpan (k, v)
  Span s sc en ec => Piece s sc en ec (_ => mapKvDoc k v)

mapKvDoc : Expr -> Expr -> Doc
mapKvDoc k v =
  let kD = noClaimDoc (_ => printExpr precPipe k)
  Cat kD (Cat (text " => ") (printExpr precTop v))

-- An interpolated expression breaks only where its own syntax does: a `match`
-- keeps its arms on their lines, and everything else stays on the literal's.  The
-- outermost one flattens those nested in it.
interpPartDoc : InterpPart -> Doc
interpPartDoc (InterpStr s) = text (stringEscaped s)
interpPartDoc (InterpExpr e) =
  let saved = !inHoleRef
  inHoleRef := True
  let printed = printExpr precTop e
  let d = if saved then printed else flatDoc printed
  inHoleRef := saved
  Cat (text "\\{") (Cat d (text "}"))

-- Escapes backslash, quote, \n, \t and \r; a printable character is itself.
stringEscaped : String -> String
stringEscaped s = stringConcat (escSChars hiddenInSource (stringToChars s))

-- The RHS after a separator (` =`, ` =>`, ` :=`): one cascade, rule 2 of the
-- layout policy above.
sepBody : String -> Expr -> Doc
sepBody sep body = sepBodyAt False sep body

-- `sameLine` keeps a body that fits on one line on the separator's line, with
-- the `where` clause that follows it below. A body that holds a block cannot
-- be one line, and goes below the separator like any other.
sepBodyAt : Bool -> String -> Expr -> Doc
sepBodyAt sameLine sep body =
  bracketed False (_ => sepBodyDoc sameLine sep body)

sepBodyDoc : Bool -> String -> Expr -> Doc
sepBodyDoc sameLine sep body
  | isGuardsBody body = printExprBody body
  | isBareBlock body = Cat (text sep) (printExprBody body)
  | isKeywordBlock body && not (commentAbove body) =
    -- `= match scrut` / `= do` stays on the head's line when that line
    -- fits; otherwise the whole block moves below the separator, so a wide
    -- head breaks at `=` before anything inside the scrutinee does.
    let b = printExprBody body
    if sameLine then
      Cat (text (sep ++ " ")) b
    else
      Alt (Cat (text (sep ++ " ")) b) (Cat (text sep) (Nest 2 (Cat Hardline b)))
  | otherwise =
    let s = (exprSpan body).startLine
    let leading = if s > 0 then popBefore s else []
    if isNonEmptyL leading then
      Cat
        (text sep)
        (Nest
          2
          (Cat
            Hardline
            (Cat
              (leadingCommentsDoc leading s)
              (soloDoc body (_ => printExprBody body)))))
    else if isDelimitedBody body || appHugsLast body then
      Hang sep (soloDoc body (_ => printExprBody body))
    else if sameLine then
      let solo = soloDoc body (_ => printExprBody body)
      let flat = flatDoc solo
      if docHasHardline flat then
        Cat (text sep) (group (nest (Cat Line solo)))
      else
        Cat (text (sep ++ " ")) flat
    else
      Cat
        (text sep)
        (group (nest (Cat Line (soloDoc body (_ => printExprBody body)))))

-- Is a comment pending above the first line of `e`?
commentAbove : Expr -> Bool
commentAbove e =
  let s = (exprSpan e).startLine
  not !noClaimRef && s > 0 && pendingWithin 0 (s - 1)

-- An expression in body/statement position (the same doc `printExpr` builds;
-- kept as its own name for the call sites that read as "the body").
printExprBody : Expr -> Doc
printExprBody e = printExpr precTop e

stmtPiece : DoStmt -> Piece
stmtPiece st = match stmtSpan st
  Span s sc en ec => match unitStartAt 1 s sc
    (s2, sc2) => Piece s2 sc2 en ec (_ => printDoStmt st)

printBlock : List DoStmt -> Doc
printBlock stmts = printBlockPieces (map stmtPiece stmts)

printBlockPieces : List Piece -> Doc
printBlockPieces pieces = indentBlock (joinHard (pieceDocsHard pieces))

-- A `let … in` chain whose innermost body is a block, as the pieces of one
-- block with each binding a `let` statement: the parser opens a block after
-- `=` or `=>`, never after `in`, so `let … in` followed by a block on the next
-- lines does not read back.  Desugar makes this shape from a `where` over a
-- block body.
letBlockPieces : Expr -> Option (List Piece)
letBlockPieces (ELoc _ e) = letBlockPieces e
letBlockPieces (EBlock stmts) = Some (map stmtPiece stmts)
letBlockPieces (ELet site isf pat rhs body) =
  map (stmtPiece (DoLet False isf pat rhs site) :: _) (letBlockPieces body)
letBlockPieces (ELetGroup binds body) = do
  heads <- letRecPieces binds
  rest <- letBlockPieces body
  pure (heads ++ rest)
-- Any other node ends the chain on a body that is not a block.
-- lint-disable-next-line rule-walker-wildcard
letBlockPieces _ = None

-- One `let` statement per binding (`groupLetKeyword`); a binding of several
-- clauses has no one-statement spelling, so the group stays `let rec … in`.
letRecPieces : List LetBind -> Option (List Piece)
letRecPieces [] = Some []
letRecPieces ((LetBind name [FunClause pats rhs] _ _) :: rest) =
  map (letRecPiece name pats rhs :: _) (letRecPieces rest)
letRecPieces _ = None

letRecPiece : String -> List Pat -> Expr -> Piece
letRecPiece name pats rhs = match exprSpan rhs
  Span s sc en ec => Piece s sc en ec (_ =>
    Cat
      (groupLetKeyword pats rhs)
      (Cat
        (text name)
        (Cat
          (concatD (map (p => Cat (text " ") (printPatAtom p)) pats))
          (sepBody " =" rhs))))

-- The keyword that spells a group's binding as a `let` of its own: `let rec`
-- takes functions only, so a value binding is a plain `let`.
groupLetKeyword : List Pat -> Expr -> Doc
groupLetKeyword pats rhs = match (pats, unwrapLams rhs)
  ([], ([], _)) => text "let "
  _ => text "let rec "

printDoStmt : DoStmt -> Doc
printDoStmt (DoBind pat e) =
  Cat (printPatNoBareOr pat) (Cat (text " <- ") (printExprBody e))
printDoStmt (DoExpr e) = printExprBody e
printDoStmt (DoLet isMut False pat e _) =
  Cat
    (text "let ")
    (Cat (if isMut then text "mut " else Nil) (letBindingDoc pat e))
printDoStmt (DoLet isMut True pat e _) = printDoLetRec isMut pat e
printDoStmt (DoAssign x e) = Cat (text x) (sepBody " =" e)

-- The `let`-binder pattern position is special: `letKind` (parser.mdk) reads
-- a leading bare identifier as the start of a plain/function-shaped binder
-- before it ever tries full pattern syntax, so a pattern shape that itself
-- starts with a bare identifier — an as-pattern (`p@(...)`) or a cons
-- pattern (`x :: xs`) — must be parenthesized here to force the parser back
-- onto the general-pattern path. Every other pattern shape already
-- self-delimits (`(a, b)`, `[a, b]`, a parenthesized `PCon`, `Rec { … }`) or
-- is the plain identifier the fast path is written for (`PVar`) (#2908).
printLetBinderPat : Pat -> Doc
printLetBinderPat pat =
  if letBinderNeedsParens pat then
    Cat (text "(") (Cat (printPat pat) (text ")"))
  else
    printPat pat

-- A recursive block `let`: either a curried function form (`let f a b = …`,
-- always self-recursive with no keyword needed) or an explicit `let rec name
-- = …` wrapping an already-written lambda. Losing this distinction and
-- always printing the plain `let pat = rhs` form drops the recursion the
-- source asked for (#2932).
printDoLetRec : Bool -> Pat -> Expr -> Doc
printDoLetRec isMut (PVar f _ _) rhs = match unwrapLams rhs
  ([], body) =>
    Cat
      (text "let rec ")
      (Cat
        (if isMut then text "mut " else Nil)
        (Cat (text f) (sepBody " =" body)))
  (args, body) =>
    Cat
      (text "let ")
      (Cat
        (if isMut then text "mut " else Nil)
        (Cat
          (Cat
            (text f)
            (concatD (map (p => Cat (text " ") (printPatAtom p)) args)))
          (sepBody " =" body)))
printDoLetRec isMut pat rhs =
  Cat
    (text "let rec ")
    (Cat
      (if isMut then text "mut " else Nil)
      (Cat (printLetBinderPat pat) (sepBody " =" rhs)))

-- `let [f args] = rhs in body`: one line when it fits, else the body drops one
-- step below the line-final `in`.
printELet : Bool -> Pat -> Expr -> Expr -> Doc
printELet True (PVar f _ _) rhs e2 = match unwrapLams rhs
  -- `let rec` of a value is an error, which a plain `let` would hide.
  ([], _) => letInDoc (text "let rec \{f}") rhs e2
  (args, body) =>
    let headD =
      Cat
        (text "let ")
        (Cat
          (text f)
          (concatD (map (p => Cat (text " ") (printPatAtom p)) args)))
    letInDoc headD body e2
printELet _ pat e1 e2 = match letAnnotRhs pat e1
  Some (ty, inner) =>
    letInDoc
      (Cat (text "let ") (Cat (printLetBinderPat pat) (annotSuffixDoc ty)))
      inner
      e2
  None => letInDoc (Cat (text "let ") (printLetBinderPat pat)) e1 e2

letBindingDoc : Pat -> Expr -> Doc
letBindingDoc pat e = match letAnnotRhs pat e
  Some (ty, inner) =>
    Cat (printLetBinderPat pat) (Cat (annotSuffixDoc ty) (sepBody " =" inner))
  None => Cat (printLetBinderPat pat) (sepBody " =" e)

annotSuffixDoc : Ty -> Doc
annotSuffixDoc ty = Cat (text " : ") (printType ty)

letInDoc : Doc -> Expr -> Expr -> Doc
letInDoc headD rhs e2 =
  let rhsD = closedBefore rhs (noClaimDoc (_ => printExprBody rhs))
  let bodyD = soloDoc e2 (_ => printExprBody e2)
  group
    (Cat
      headD
      (Cat (text " = ") (Cat rhsD (Cat (text " in") (nest (Cat Line bodyD))))))

-- An expression that more text follows on its last line (the `in` of a `let`,
-- the `then` of a condition, the `..` of a range), bracketed when it breaks
-- over lines and that last line sits inside a block it opens: the text would
-- otherwise join the block.  A block form always breaks (`endsInLayoutBlock`);
-- an `if` or a lambda does when it is too wide for its line
-- (`endsIndentedWhenBroken`).
closedBefore : Expr -> Doc -> Doc
closedBefore e d
  | docHasHardline d && endsInLayoutBlock e = Cat (text "(") (Cat d (text ")"))
  | endsIndentedWhenBroken e = bracketedWhenBroken d
  | otherwise = d

-- Expression-position `let rec f args = rhs in body` (one binding).  A group
-- with several bindings cannot be spelled in expression position; it prints as
-- nested `let … in` forms.
letRecInDoc : List LetBind -> Expr -> Doc
letRecInDoc binds body = go binds
  where
    go [] = printExprBody body
    go ((LetBind name clauses _ _) :: rest) =
      let inner = go rest
      match clauses
        [FunClause pats rhs] =>
          let headD =
            Cat
              (groupLetKeyword pats rhs)
              (Cat
                (text name)
                (concatD (map (p => Cat (text " ") (printPatAtom p)) pats)))
          let rhsD =
            closedBefore
              rhs
              (withBound (exprSpan body).startLine (_ => printExprBody rhs))
          group
            (Cat
              headD
              (Cat
                (text " = ")
                (Cat rhsD (Cat (text " in") (nest (Cat Line inner))))))
        _ => inner

-- `if c then t else e`: one line when it fits; else `then`/`else` on their
-- own lines with the branches one step below; an `if` in else position
-- ladders as `else if`.  Block branches (`then do`, `else match`) always break.
printIf : Expr -> Expr -> Expr -> Doc
printIf c t els = group (ifLadder c t els)

ifLadder : Expr -> Expr -> Expr -> Doc
ifLadder c t els =
  let condD = noClaimDoc (_ => condExprDoc c)
  let mkBranch =
    _ => ifBranchOf "then" t (if isUnitLit els then
      printExprBody
    else
      beforeElseDoc)
  let thenD = withBound (exprSpan els).startLine mkBranch
  let elseD = ifElsePart els
  Cat (text "if ") (Cat condD (Cat (text " ") (Cat thenD elseD)))

-- `if let p = e then t else f`.  Its branches are expressions, never blocks, so
-- the broken form is read only between brackets, where a line break is free.
ifLetDoc : (Pat, Expr, Expr, Expr) -> Doc
ifLetDoc (p, sc, t, els) =
  let scD = noClaimDoc (_ => condExprDoc sc)
  -- Between brackets no line break ends the branch either.
  let mkBranch =
    _ => ifBranchOf "then" t (if danglesElse t then parenDoc else printExprBody)
  let thenD = withBound (exprSpan els).startLine mkBranch
  Cat
    (text "if let ")
    (Cat
      (printPatListElem p)
      (Cat
        (text " = ")
        (Cat
          scD
          (Cat (text " ") (Cat thenD (Cat Line (ifBranch "else" els)))))))

ifElsePart : Expr -> Doc
ifElsePart els
  | isUnitLit els = Nil
  | otherwise = match stripLocE els
    EIf c2 t2 e2 => Cat Line (Cat (text "else ") (ifLadder c2 t2 e2))
    _ => Cat Line (ifBranch "else" els)

-- `kw` + its branch: a `do`/`match` keeps its keyword adjacent; a bare block
-- indents under the keyword; anything else hangs one step below when broken.
ifBranch : String -> Expr -> Doc
ifBranch kw b = ifBranchOf kw b printExprBody

ifBranchOf : String -> Expr -> (Expr -> Doc) -> Doc
ifBranchOf kw b print = bracketed False (_ => ifBranchDoc kw b print)

ifBranchDoc : String -> Expr -> (Expr -> Doc) -> Doc
ifBranchDoc kw b print
  | isBareBlock b = Cat (text kw) (printExprBody b)
  | isKeywordBlock b && not (commentAbove b) =
    Cat (text kw) (Cat (text " ") (printExprBody b))
  | otherwise = Cat (text kw) (nest (Cat Line (soloDoc b (_ => print b))))

-- A `then` branch with an `else` after it.  On one line that `else` belongs to the
-- nearest `if`, so a branch that ends in an `if` without one is parenthesized;
-- broken, the branch's own indentation ends it.
beforeElseDoc : Expr -> Doc
beforeElseDoc b =
  let d = printExprBody b
  if danglesElse b then
    Cat (FlatAlt Nil (text "(")) (Cat d (FlatAlt Nil (text ")")))
  else
    d

printMatch : Expr -> List Arm -> Doc
printMatch sc arms =
  let (Span s _ en _) = exprSpan sc
  let mk = _ => matchScrutineeDoc sc
  let scD =
    if isDelimitedBody sc then
      withinBrackets en mk
    else
      noClaimDoc (_ => withBound s mk)
  Cat (text "match ") (Cat scD (printMatchArms arms))

-- A scrutinee wraps only INSIDE brackets: the lexer reads a deeper line after a
-- bare `match …` header as the arms block.  An atom (already bracketed) prints
-- normally; anything else prints flat when that fits the line, else
-- parenthesized so it may break inside.  An application that hugs a literal
-- which breaks one element per line breaks inside that literal's own brackets
-- instead, and needs no parentheses.  The broken literal ends with a comma,
-- which the next run reads as a forced break, so both runs must reach the one
-- layout: flat on the separator's line, flat one step below it, or hugged on
-- the separator's line (`AltBelow`).
-- A bracketed literal keeps the comments between its brackets (`printMatch`).  Any
-- other scrutinee is printed with no comment in reach: one inside it moves to the
-- first arm, where the next run finds it, and one of an arm is not its own.
matchScrutineeDoc : Expr -> Doc
matchScrutineeDoc sc =
  let d = printExpr precTop sc
  let wrapped = Cat (text "(") (Cat d (text ")"))
  if exprPrec sc >= precAtom then
    d
  else if docHasHardline d then
    -- a forced break (a magic-comma literal, a preserved blank line) must
    -- not be flattened into text; a hugged last argument keeps its opener
    -- on the `match` line and breaks inside its own brackets.  A hugged
    -- application whose hug form overflows explodes one argument per line,
    -- which needs the parentheses.
    if appHugsLast sc then
      Alt d wrapped
    else if isDelimitedBody sc then
      d
    else
      wrapped
  else
    let flat = renderFlat d
    if hugsPerLineLiteral sc then
      AltBelow
        (stringLength "match " + stringLength flat)
        (text flat)
        (Alt d wrapped)
    else
      Alt (text flat) wrapped

-- An arm's start is its pattern's position, which a bare constructor pattern
-- (`None =>`) does not carry — the parser records every arm's start position
-- (the parser's arm-start table), and the latest recorded start at or before the arm's first
-- located token is the arm's own.
armPiece : Arm -> Piece
armPiece arm = match armSpan arm
  Span s sc en ec => match unitStartAt 0 s sc
    (s2, sc2) => Piece s2 sc2 en ec (_ => matchArmDoc arm)

printMatchArms : List Arm -> Doc
printMatchArms arms = indentBlock (joinHard (pieceDocsHard (map armPiece arms)))

matchArmDoc : Arm -> Doc
matchArmDoc (Arm pat guards body) =
  let guardsD = noClaimDoc (_ => matchGuardsDoc guards)
  Cat (printPatArm pat) (Cat guardsD (armBodyDoc body))

-- An arm body that carries a `where` (an `ELetGroup`).  The body is its own unit:
-- a comment on the body's line belongs to the body, not to the bindings after
-- it, whose lines the group's span covers.
--
-- `where` follows the body on its last line, bindings indented under it.  The
-- body's trailing comment moves to that `where` line, since any text after the
-- body's own line would sit inside the comment.  No `let … in` form reads back
-- as the group: `let rec` takes functions only, and nested `let`s scope each
-- binding over only the ones after it.
armBodyDoc : Expr -> Doc
armBodyDoc body = match stripLocE body
  ELetGroup binds inner => whereArmDoc binds inner
  _ => sepBody " =>" body

-- The body is printed once, without claiming its comments.  A body that breaks
-- over lines (a magic-comma list) keeps its own layout, and `where` follows its
-- last line; any other body is forced flat onto the arm line.  A broken body
-- whose last line sits inside a block it opens (`endsInLayoutBlock`) is
-- parenthesized: `where` on that line would join the inner block's last arm or
-- statement instead of the arm.
whereArmDoc : List LetBind -> Expr -> Doc
whereArmDoc binds inner =
  let bodyD = noClaimDoc (_ => printExprBody inner)
  match exprSpan inner
    Span _ _ en ec =>
      let trailDoc =
        concatD (map (c => LineComment (pcText c)) (popTrailingAt en ec))
      let headD =
        if not (docHasHardline bodyD) then
          text (" => " ++ renderFlat bodyD)
        else if endsInLayoutBlock inner then
          Cat (text " => (") (Cat bodyD (text ")"))
        else
          Cat (text " => ") bodyD
      Cat
        headD
        (Cat (text " where") (Cat trailDoc (Nest 2 (letGroupClauses binds))))

matchGuardsDoc : List Guard -> Doc
matchGuardsDoc [] = Nil
matchGuardsDoc guards =
  Cat (text " if ") (sepBy (text ", ") (map guardDoc guards))

-- The parser reads a guard's expression at the pipe level, so an assignment, a
-- lambda or an annotation keeps its parentheses.
guardDoc : Guard -> Doc
guardDoc (GBool g) = printExpr precPipe g
guardDoc (GBind gp g) =
  Cat (printPatNoBareOr gp) (Cat (text " <- ") (printExpr precPipe g))

-- A condition (`if c then`) is followed by more text on its last line,
-- so a form that carries its own trailing text (`match` arms, `if … then`,
-- `let … in`, a `: ty` annotation) keeps its parentheses: it would otherwise
-- swallow what follows.
condExprDoc : Expr -> Doc
condExprDoc c = match stripLocE c
  EMatch _ _ => parenDoc c
  EIf _ _ _ => parenDoc c
  ELet _ _ _ _ _ => parenDoc c
  ELetGroup _ _ => parenDoc c
  EAnnot _ _ => parenDoc c
  EDo _ _ => parenDoc c
  ELam _ _ => parenDoc c
  _ => closedBefore c (printExpr precTop c)

-- Function/where guard arms: indented block of `| guards = body`.
guardArmPiece : GuardArm -> Piece
guardArmPiece arm = match guardArmSpan arm
  Span s sc en ec => Piece s sc en ec (_ => guardArmDoc arm)

printGuardArms : List GuardArm -> Doc
printGuardArms arms =
  indentBlock (joinHard (pieceDocsHard (map guardArmPiece arms)))

guardArmDoc : GuardArm -> Doc
guardArmDoc (GuardArm guards body) =
  let hd =
    noClaimDoc (_ => Cat (text "| ") (sepBy (text ", ") (map guardDoc guards)))
  Cat hd (sepBody " =" body)

-- Every binary operator is spaced.  A chain of operators at one precedence
-- level is one group: `a op b op c` flat, else one operand per line with the
-- operator LEADING.  Tighter-binding sub-chains are their own groups.
printBinOp : Expr -> Doc
printBinOp e =
  let op = topOp e
  let prec = binopPrec op
  if op == ":=" then match stripLocE e
    EBinOp _ l r _ => Cat (printExpr (precAssign + 1) l) (sepBody " :=" r)
    _ => Nil
  else
    -- A same-level operand is parenthesized on the side the operator does not
    -- associate to; the collected spine never holds one on the other side.

    let ra = isRightAssoc op
    let headPrec = if ra then prec + 1 else prec
    let rightPrec = prec + 1
    match collectChain prec [] e
      (head, rights) =>
        let headPiece = match exprSpan head
          Span s sc en ec => Piece s sc en ec (_ => printOperand headPrec head)
        let ps = headPiece :: map (r => rightPiece rightPrec r) rights
        let outs = pieceDocs noSep ps
        group (nest (joinLine outs))

rightPiece : Int -> (String, Expr) -> Piece
rightPiece rightPrec (o, r) = match exprSpan r
  Span s sc en ec => Piece s sc en ec (_ =>
    Cat (text o) (Cat (text " ") (printOperand rightPrec r)))

-- An operand of a chain: its own precedence-correct doc; an application or a
-- lambda breaks inside itself.
printOperand : Int -> Expr -> Doc
printOperand prec e = printExpr prec e

-- `head arg … arg`: one line when it fits; else, when the last argument is
-- self-indenting (a lambda, a block, a literal) and the others fit whole ahead of
-- it, hug it — `head a (x =>` and break inside; else one argument per line, one
-- step in.
printAppSpine : Expr -> Doc
printAppSpine e = match collectApp [] e
  (head, []) => printExpr precApp head
  (head, args) =>
    -- A prefix-operator head keeps its parens: `!fr 41` reads as `!(fr 41)`.
    let headD = printExpr precPostfix head
    let ps = argPiecesIndexed head args
    if appHugsLast e && not (anyCommented ps) then
      let initOuts = pieceDocs noSep (argPiecesIndexed head (initList args))
      let initDocs = map pieceOutDoc initOuts
      match last args
        Some lastArg => match lastArgDocs head (argBefore head args) lastArg
          (openD, closedD) =>
            let explode =
              group
                (Nest
                  2
                  (Cat headD (argLines head args (initDocs ++ [closedD]))))
            let hug =
              Cat
                headD
                (Cat
                  (concatD (map (d => Cat (text " ") (Whole d)) initDocs))
                  (Cat (text " ") openD))
            group (Alt hug explode)
        None => headD
    else
      let outs = pieceDocs noSep ps
      group (Nest 2 (Cat headD (argLines head args (map pieceOutDoc outs))))

-- The arguments, each on a line of its own when the application breaks.  A line
-- outside brackets cannot start with a tight `-1`, which stays on the line of what it
-- follows.
argLines : Expr -> List Expr -> List Doc -> Doc
argLines head args docs = concatD (zipWith argLine args docs)
  where
    freeLines = !bracketedRef
    tight arg =
      not freeLines
        && isTightNegLitArg arg
        && not (headIsNumericHead (stripLocE head))
    argLine arg d = Cat (if tight arg then text " " else Line) d

-- The last argument of a hugging application, as (open, closed): the open
-- form renders broken (`(x =>` with the body below, `[` with the elements
-- below); the closed form is the ordinary one-line-when-it-fits doc.  Both
-- share one body doc, so comments inside it are placed exactly once.
-- `before` is what the spine prints just ahead of this argument: the argument
-- before it, or the head when it is the sole argument (`appArgDoc`).
lastArgDocs : Expr -> Expr -> Expr -> (Doc, Doc)
lastArgDocs head before arg = match stripLocE arg
  ELam pats body =>
    let patsD = lamParamsDoc pats
    let bodyPart = sepBody " =>" body
    let openD = Cat (text "(") (Cat patsD (Cat (openBody bodyPart) (text ")")))
    let closedD = Cat (text "(") (Cat patsD (Cat bodyPart (text ")")))
    (openD, closedD)

  _ =>
    let d = appArgDoc head before arg
    (openDoc d, d)

-- A separator+body doc with its width group removed, so the body always
-- drops below the separator.
openBody : Doc -> Doc
openBody (Cat s (Group g)) = Cat s g
openBody (Hang sep d) = hangInline sep d
openBody d = d

-- A doc with its outermost width group removed (through one layer of parens).
openDoc : Doc -> Doc
openDoc (Group d) = d
openDoc (Cat (Text "(") (Cat (Group d) (Text ")"))) =
  Cat (text "(") (Cat d (text ")"))
openDoc (Cat (Text "(") (Cat d (Text ")"))) = Cat (text "(") (Cat d (text ")"))
openDoc d = d

argPieceAt : Expr -> Expr -> Expr -> Piece
argPieceAt head before arg = match exprSpan arg
  Span s sc en ec => Piece s sc en ec (_ => appArgDoc head before arg)

-- Piece a whole argument list, each argument with what the spine prints just
-- ahead of it: the head for the first, the argument before it for the rest.
argPiecesIndexed : Expr -> List Expr -> List Piece
argPiecesIndexed head args = go head args
  where
    go _ [] = []
    go before (a :: rest) = argPieceAt head before a :: go a rest

-- An application argument: atom-parenthesized by precedence, EXCEPT a tight
-- negative literal (`f -1`) under a non-numeric head and a Ref deref (`f !r`),
-- which the parser reads as arguments in their own right and which must print
-- bare to round-trip to the same node.  A record update that follows a bare
-- constructor, the head or the argument `before` it, is force-parenthesized
-- regardless of its own precedence: `Con { … }` reparses as a brace attached
-- to `Con` itself (`upperBrace`, parser.mdk), not as a record-shaped argument
-- after `Con` (#2909).
appArgDoc : Expr -> Expr -> Expr -> Doc
appArgDoc head before x =
  if ctorArgNeedsParens before x then
    Cat (text "(") (Cat (printExpr precTop x) (text ")"))
  else if isTightNegLitArg x && not (headIsNumericHead (stripLocE head)) then
    printExprRaw None (stripLocE x)
  else if isTightDerefArg x then
    printExprRaw None (stripLocE x)
  else
    printExpr precPostfix x

-- The RHS of `<header> = <body>`.
export
printDefRhs : Expr -> Doc
printDefRhs body = match stripLocE body
  EGuards arms => printGuardArms arms
  ELetGroup binds inner => printWhere binds inner
  _ => sepBody " =" body

-- `body` + an indented `where` block (decl-body position only). The body's
-- comments stop at the `where` line: a comment after it belongs to the block,
-- and one between the body and `where` stays between them.
printWhere : List LetBind -> Expr -> Doc
printWhere binds inner =
  let whereLine = whereKeywordLine binds inner
  let bodyD = withBound whereLine (_ =>
    if isGuardsBody inner then
      printGuardArms (guardArmsOf inner)
    else
      sepBodyAt True " =" inner)
  let above = if whereLine > 0 then popBefore whereLine else []
  let aboveD = concatD (map (c => Cat Hardline (text (pcText c))) above)
  Cat
    bodyD
    (Nest
      2
      (Cat
        aboveD
        (Cat Hardline (Cat (text "where") (Nest 2 (letGroupClauses binds))))))

-- The line of the `where` keyword that opens [binds], or 0 when the parser
-- recorded none after the body (a tree that was not parsed from this source).
whereKeywordLine : List LetBind -> Expr -> Int
whereKeywordLine ((LetBind _ (clause :: _) _ _) :: _) inner = match (
  clauseSpan clause,
  exprSpan inner,
)
  (Span s sc _ _, Span _ _ bodyEnd _) => match unitStartAt 3 s sc
    (first, firstCol) => match unitStartAt 5 first firstCol
      (line, col) =>
        if first == 0 || line == first && col == firstCol || line < bodyEnd then
          0
        else
          line
whereKeywordLine _ _ = 0

-- The clauses of a `where` block, one per line (comments and blank lines
-- between them preserved).
letGroupClauses : List LetBind -> Doc
letGroupClauses bindings =
  Cat Hardline (joinHard (pieceDocsHard (clausePieces bindings)))

clausePieces : List LetBind -> List Piece
clausePieces [] = []
clausePieces ((LetBind name clauses _ _) :: rest) =
  map (c => clausePiece name c) clauses ++ clausePieces rest

clausePiece : String -> FunClause -> Piece
clausePiece name (FunClause pats rhs) = match clauseSpan (FunClause pats rhs)
  Span s sc en ec => match unitStartAt 3 s sc
    (s2, sc2) =>
      Piece s2 sc2 en ec (_ => Cat (defHeader name pats) (printDefRhs rhs))

-- `name args` of a function definition / method clause
export
defHeader : String -> List Pat -> Doc
defHeader n pats =
  Cat (text n) (concatD (map (p => Cat (text " ") (printPatAtom p)) pats))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "stripLocE" false) (mem "Loc" false) (mem "Ty" false) (mem "Pat" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "zipWith" false))))
(DUse false (UseGroup ("support" "char") ((mem "hiddenInSource" false))))
(DUse false (UseGroup ("support" "util") ((mem "u64HalvesHex" false) (mem "isNonEmptyL" false) (mem "initList" false))))
(DUse false (UseGroup ("tools" "printer_comments") ((mem "pcText" false) (mem "popBefore" false) (mem "popTrailingAt" false) (mem "withBound" false) (mem "withinBrackets" false) (mem "noClaimRef" false) (mem "noClaimDoc" false) (mem "pendingWithin" false))))
(DUse false (UseGroup ("tools" "printer_doc") ((mem "Doc" true) (mem "text" false) (mem "group" false) (mem "nest" false) (mem "sepBy" false) (mem "concatD" false) (mem "indentBlock" false) (mem "hangInline" false) (mem "flatDoc" false) (mem "renderFlat" false) (mem "docHasHardline" false))))
(DUse false (UseGroup ("tools" "printer_literals") ((mem "escSChars" false) (mem "printLit" false))))
(DUse false (UseGroup ("tools" "printer_patterns") ((mem "printPat" false) (mem "printPatAtom" false) (mem "lamParamsDoc" false) (mem "printPatNoBareOr" false) (mem "printPatListElem" false) (mem "printPatArm" false))))
(DUse false (UseGroup ("tools" "printer_pieces") ((mem "Piece" true) (mem "pieceOutDoc" false) (mem "pieceDocs" false) (mem "pieceDocsHard" false) (mem "leadingCommentsDoc" false) (mem "noSep" false) (mem "soloDoc" false) (mem "joinHard" false) (mem "joinLine" false) (mem "anyCommented" false) (mem "bracketedRef" false) (mem "bracketed" false) (mem "delimitedPieces" false) (mem "filledDocs" false) (mem "bracedPieces" false) (mem "bracedAfter" false) (mem "inHoleRef" false) (mem "literalForced" false))))
(DUse false (UseGroup ("tools" "printer_precedence") ((mem "precTop" false) (mem "precAssign" false) (mem "precPipe" false) (mem "precInfix" false) (mem "precApp" false) (mem "precUnary" false) (mem "precPostfix" false) (mem "precAtom" false) (mem "binopPrec" false) (mem "isRightAssoc" false) (mem "exprPrec" false))))
(DUse false (UseGroup ("tools" "printer_shapes") ((mem "isKeywordBlock" false) (mem "ifLetParts" false) (mem "isBareBlock" false) (mem "isGuardsBody" false) (mem "isUnitLit" false) (mem "isDelimitedBody" false) (mem "appHugsLast" false) (mem "isFillable" false) (mem "startsWithMinus" false) (mem "endsWithBrace" false) (mem "dottedAssigns" false) (mem "looserThanPipe" false) (mem "letBinderNeedsParens" false) (mem "letAnnotRhs" false) (mem "endsIndentedWhenBroken" false) (mem "unwrapLams" false) (mem "danglesElse" false) (mem "hugsPerLineLiteral" false) (mem "endsInLayoutBlock" false) (mem "topOp" false) (mem "collectChain" false) (mem "argBefore" false) (mem "ctorArgNeedsParens" false) (mem "isTightDerefArg" false) (mem "isTightNegLitArg" false) (mem "headIsNumericHead" false) (mem "collectApp" false) (mem "guardArmsOf" false))))
(DUse false (UseGroup ("tools" "printer_spans") ((mem "Span" true) (mem "exprSpan" false) (mem "kvSpan" false) (mem "clauseSpan" false) (mem "armSpan" false) (mem "guardArmSpan" false) (mem "stmtSpan" false) (mem "unitStartAt" false))))
(DUse false (UseGroup ("tools" "printer_types") ((mem "printType" false))))
(DTypeSig false "exprPiece" (TyFun (TyCon "Expr") (TyCon "Piece")))
(DFunDef false "exprPiece" ((PVar "e")) (EMatch (EApp (EVar "exprSpan") (EVar "e")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e")))))))
(DTypeSig false "collectionDoc" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Doc"))))))
(DFunDef false "collectionDoc" ((PVar "open_") (PVar "close_") (PVar "loc") (PVar "es")) (EBlock (DoLet false false (PVar "forced") (EApp (EVar "literalForced") (EVar "loc"))) (DoLet false false (PVar "ps") (EApp (EApp (EVar "map") (EVar "exprPiece")) (EVar "es"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "forced")) (EApp (EVar "isFillable") (EVar "es"))) (EApp (EVar "not") (EApp (EVar "anyCommented") (EVar "ps")))) (EApp (EApp (EApp (EVar "filledDocs") (EVar "open_")) (EVar "close_")) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e")))) (EVar "es"))) (EApp (EApp (EApp (EApp (EVar "delimitedPieces") (EVar "open_")) (EVar "close_")) (EVar "forced")) (EVar "ps"))))))
(DTypeSig true "printExpr" (TyFun (TyCon "Int") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "printExpr" ((PVar "minPrec") (PVar "e")) (EIf (EBinOp "<" (EApp (EVar "exprPrec") (EVar "e")) (EVar "minPrec")) (EApp (EVar "parenDoc") (EVar "e")) (EApp (EApp (EVar "printExprRaw") (EVar "None")) (EVar "e"))))
(DTypeSig false "parenDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "parenDoc" ((PVar "e")) (EBlock (DoLet false false (PVar "d") (EMatch (EApp (EVar "ifLetParts") (EVar "e")) (arm (PCon "Some" (PVar "parts")) () (EApp (EVar "group") (EApp (EVar "ifLetDoc") (EVar "parts")))) (arm (PCon "None") () (EApp (EApp (EVar "printExprRaw") (EVar "None")) (EVar "e"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")"))))))))
(DTypeSig false "bracketedWhenBroken" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "bracketedWhenBroken" ((PVar "d")) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "FlatAlt") (EApp (EVar "text") (ELit (LString "(")))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EApp (EVar "FlatAlt") (EApp (EVar "text") (ELit (LString ")")))) (EVar "Nil"))))))
(DTypeSig false "doKeyword" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "doKeyword" ((PCon "True")) (ELit (LString "defer")))
(DFunDef false "doKeyword" ((PCon "False")) (ELit (LString "do")))
(DTypeSig false "printExprRaw" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "printExprRaw" (PWild (PCon "ELit" (PVar "l"))) (EApp (EVar "printLit") (EVar "l")))
(DFunDef false "printExprRaw" (PWild (PCon "ENumLit" (PVar "n") PWild (PVar "lx"))) (EApp (EVar "text") (EIf (EBinOp "==" (EVar "lx") (ELit (LString ""))) (EApp (EVar "intToString") (EVar "n")) (EVar "lx"))))
(DFunDef false "printExprRaw" (PWild (PCon "EWideLit" (PVar "hi") (PVar "lo") PWild (PVar "lx"))) (EApp (EVar "text") (EIf (EBinOp "==" (EVar "lx") (ELit (LString ""))) (EBinOp "++" (ELit (LString "0x")) (EApp (EApp (EVar "u64HalvesHex") (EVar "hi")) (EVar "lo"))) (EVar "lx"))))
(DFunDef false "printExprRaw" (PWild (PCon "EVar" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "ERef" (PVar "n") PWild)) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EMethodRef" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EDictApp" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EVar "printAppSpine") (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))))
(DFunDef false "printExprRaw" (PWild (PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "Cat") (EApp (EVar "lamParamsDoc") (EVar "pats"))) (EApp (EApp (EVar "sepBody") (ELit (LString " =>"))) (EVar "body"))))
(DFunDef false "printExprRaw" (PWild (PAs "e" (PCon "ELet" PWild (PVar "isf") (PVar "pat") (PVar "rhs") (PVar "e2")))) (EMatch (EApp (EVar "letBlockPieces") (EVar "e")) (arm (PCon "Some" (PVar "pieces")) () (EApp (EVar "printBlockPieces") (EVar "pieces"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "printELet") (EVar "isf")) (EVar "pat")) (EVar "rhs")) (EVar "e2")))))
(DFunDef false "printExprRaw" (PWild (PAs "e" (PCon "ELetGroup" (PVar "bindings") (PVar "body")))) (EMatch (EApp (EVar "letBlockPieces") (EVar "e")) (arm (PCon "Some" (PVar "pieces")) () (EApp (EVar "printBlockPieces") (EVar "pieces"))) (arm (PCon "None") () (EApp (EApp (EVar "letRecInDoc") (EVar "bindings")) (EVar "body")))))
(DFunDef false "printExprRaw" (PWild (PCon "EIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "printIf") (EVar "c")) (EVar "t")) (EVar "e")))
(DFunDef false "printExprRaw" (PWild (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") (PVar "rf"))) (EApp (EVar "printBinOp") (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "l")) (EVar "r")) (EVar "rf"))))
(DFunDef false "printExprRaw" (PWild (PCon "EUnOp" (PVar "op") (PVar "e") PWild)) (EIf (EBinOp "||" (EApp (EVar "startsWithMinus") (EVar "e")) (EBinOp "&&" (EBinOp "==" (EVar "op") (ELit (LString "!"))) (EApp (EVar "isTightDerefArg") (EVar "e")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precUnary")) (EVar "e"))) (EApp (EVar "text") (ELit (LString ")")))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EApp (EVar "printExpr") (EVar "precUnary")) (EVar "e")))))
(DFunDef false "printExprRaw" (PWild (PCon "EFieldAccess" (PVar "e") (PVar "f") PWild)) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString ".")))) (EApp (EVar "text") (EVar "f")))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "ERecordCreate" (PVar "n") PWild (PVar "fs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EApp (EVar "bracedPieces") (ELit (LString "{"))) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EVar "map") (EVar "fieldAssignPiece")) (EVar "fs"))))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "ERecordUpdate" (PVar "e") (PVar "fs") PWild)) (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "{ ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "updateBaseDoc") (EVar "e"))) (EApp (EVar "text") (ELit (LString " |")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "updatePieces") (EVar "headD")) (EVar "loc")) (EVar "e")) (EVar "fs")))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EVariantUpdate" (PVar "c") PWild (PVar "e") (PVar "fs"))) (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "c"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " { ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "updateBaseDoc") (EVar "e"))) (EApp (EVar "text") (ELit (LString " |"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "updatePieces") (EVar "headD")) (EVar "loc")) (EVar "e")) (EVar "fs")))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EApp (EApp (EVar "collectionDoc") (ELit (LString "[|"))) (ELit (LString "|]"))) (EVar "loc")) (EVar "es")))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EListLit" (PVar "es"))) (EApp (EApp (EApp (EApp (EVar "collectionDoc") (ELit (LString "["))) (ELit (LString "]"))) (EVar "loc")) (EVar "es")))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EMapLit" (PVar "n") (PVar "kvs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EApp (EVar "bracedPieces") (ELit (LString "{"))) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EVar "map") (EVar "mapKvPiece")) (EVar "kvs"))))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "ESetLit" (PVar "n") (PVar "es"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EApp (EVar "bracedPieces") (ELit (LString "{"))) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EVar "map") (EVar "setElemPiece")) (EVar "es"))))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "ETuple" (PVar "es"))) (EApp (EApp (EApp (EApp (EVar "delimitedPieces") (ELit (LString "("))) (ELit (LString ")"))) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EVar "map") (EVar "exprPiece")) (EVar "es"))))
(DFunDef false "printExprRaw" (PWild (PCon "EIndex" (PVar "e") (PVar "i"))) (EApp (EApp (EVar "Cat") (EApp (EVar "indexedDoc") (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "[")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "i"))) (EApp (EVar "text") (ELit (LString "]")))))))
(DFunDef false "printExprRaw" (PWild (PCon "EMatch" (PVar "sc") (PVar "arms"))) (EMatch (EApp (EVar "ifLetParts") (EApp (EApp (EVar "EMatch") (EVar "sc")) (EVar "arms"))) (arm (PCon "Some" (PVar "parts")) () (EApp (EVar "bracketedWhenBroken") (EApp (EVar "ifLetDoc") (EVar "parts")))) (arm (PCon "None") () (EApp (EApp (EVar "printMatch") (EVar "sc")) (EVar "arms")))))
(DFunDef false "printExprRaw" (PWild (PCon "EGuards" (PVar "arms"))) (EApp (EVar "printGuardArms") (EVar "arms")))
(DFunDef false "printExprRaw" (PWild (PCon "ESection" (PCon "SecBare" (PVar "op") PWild))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printExprRaw" (PWild (PCon "ESection" (PCon "SecRight" (PVar "op") (PVar "e") PWild))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e"))) (EApp (EVar "text") (ELit (LString ")"))))))))
(DFunDef false "printExprRaw" (PWild (PCon "ESection" (PCon "SecLeft" (PVar "e") (PVar "op") PWild))) (EBlock (DoLet false false (PVar "prec") (EIf (EApp (EVar "isRightAssoc") (EVar "op")) (EBinOp "+" (EApp (EVar "binopPrec") (EVar "op")) (ELit (LInt 1))) (EApp (EVar "binopPrec") (EVar "op")))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "prec")) (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EVar "text") (ELit (LString " _)"))))))))))
(DFunDef false "printExprRaw" (PWild (PCon "EAsPat" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "x"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@")))) (EApp (EApp (EVar "printExpr") (EVar "precAtom")) (EVar "e")))))
(DFunDef false "printExprRaw" (PWild (PCon "EOrPat" (PVar "es"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString " | ")))) (EApp (EApp (EVar "map") (EApp (EVar "printExpr") (EVar "precTop"))) (EVar "es")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printExprRaw" (PWild (PCon "EBlock" (PVar "stmts"))) (EApp (EVar "printBlock") (EVar "stmts")))
(DFunDef false "printExprRaw" (PWild (PCon "EDo" (PVar "d") (PVar "stmts"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EVar "doKeyword") (EVar "d")))) (EApp (EVar "printBlock") (EVar "stmts"))))
(DFunDef false "printExprRaw" (PWild (PCon "EAnnot" (PVar "e") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precAssign")) (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "printType") (EVar "t")))))
(DFunDef false "printExprRaw" (PWild (PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e")))
(DFunDef false "printExprRaw" (PWild (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EBinOp "+" (EVar "precInfix") (ELit (LInt 1)))) (EVar "l"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " `")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "` ")))) (EApp (EApp (EVar "printExpr") (EBinOp "+" (EVar "precInfix") (ELit (LInt 1)))) (EVar "r")))))))
(DFunDef false "printExprRaw" (PWild (PCon "EStringInterp" (PVar "parts"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "\"")))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (EVar "interpPartDoc")) (EVar "parts")))) (EApp (EVar "text") (ELit (LString "\""))))))
(DFunDef false "printExprRaw" (PWild (PCon "ERangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "[")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "closedBefore") (EVar "lo")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "lo")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EIf (EVar "incl") (ELit (LString "..=")) (ELit (LString ".."))))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "hi"))) (EApp (EVar "text") (ELit (LString "]"))))))))
(DFunDef false "printExprRaw" (PWild (PCon "ERangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "[|")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "closedBefore") (EVar "lo")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "lo")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EIf (EVar "incl") (ELit (LString "..=")) (ELit (LString ".."))))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "hi"))) (EApp (EVar "text") (ELit (LString "|]"))))))))
(DFunDef false "printExprRaw" (PWild (PCon "ESlice" (PVar "e") (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString ".[")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "closedBefore") (EVar "lo")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "lo")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EIf (EVar "incl") (ELit (LString "..=")) (ELit (LString ".."))))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "hi"))) (EApp (EVar "text") (ELit (LString "]")))))))))
(DFunDef false "printExprRaw" (PWild (PCon "EVarAt" (PVar "n") PWild)) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EMethodAt" (PVar "n") PWild PWild)) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EDictAt" (PVar "n") PWild PWild)) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "printExprRaw") (EApp (EVar "Some") (EVar "l"))) (EVar "e")))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EVar "printExprRaw") (EVar "loc")) (EVar "e")))
(DTypeSig false "indexedDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "indexedDoc" ((PVar "e")) (EIf (EApp (EVar "endsWithBrace") (EVar "e")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e"))) (EApp (EVar "text") (ELit (LString ")"))))) (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "e"))))
(DTypeSig false "updateBaseDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "updateBaseDoc" ((PVar "e")) (EBlock (DoLet false false (PVar "prec") (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EAnnot" PWild PWild) () (EVar "precTop")) (arm PWild () (EIf (EApp (EVar "looserThanPipe") (EVar "e")) (EVar "precPipe") (EVar "precTop"))))) (DoLet false false (PVar "d") (EApp (EApp (EVar "closedBefore") (EVar "e")) (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EApp (EVar "printExpr") (EVar "prec")) (EVar "e")))))) (DoExpr (EIf (EApp (EVar "docHasHardline") (EVar "d")) (EVar "d") (EApp (EVar "text") (EApp (EVar "renderFlat") (EVar "d")))))))
(DTypeSig false "updatePieces" (TyFun (TyCon "Doc") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Doc"))))))
(DFunDef false "updatePieces" ((PVar "headD") (PVar "loc") (PVar "base") (PVar "fs")) (EApp (EApp (EApp (EVar "bracedAfter") (EVar "headD")) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EVar "map") (EVar "fieldAssignPiece")) (EApp (EApp (EVar "dottedAssigns") (EVar "base")) (EVar "fs")))))
(DTypeSig false "fieldAssignPiece" (TyFun (TyCon "FieldAssign") (TyCon "Piece")))
(DFunDef false "fieldAssignPiece" ((PCon "FieldAssign" (PVar "k") (PVar "v"))) (EMatch (EApp (EVar "exprSpan") (EVar "v")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 4))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "k"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "v"))))))))))
(DTypeSig false "setElemPiece" (TyFun (TyCon "Expr") (TyCon "Piece")))
(DFunDef false "setElemPiece" ((PVar "e")) (EMatch (EApp (EVar "exprSpan") (EVar "e")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EBlock (DoLet false false (PVar "prec") (EIf (EApp (EVar "looserThanPipe") (EVar "e")) (EVar "precPipe") (EVar "precTop"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "printExpr") (EVar "prec")) (EVar "e")))))))))
(DTypeSig false "mapKvPiece" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyCon "Piece")))
(DFunDef false "mapKvPiece" ((PTuple (PVar "k") (PVar "v"))) (EMatch (EApp (EVar "kvSpan") (ETuple (EVar "k") (EVar "v"))) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "mapKvDoc") (EVar "k")) (EVar "v")))))))
(DTypeSig false "mapKvDoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "mapKvDoc" ((PVar "k") (PVar "v")) (EBlock (DoLet false false (PVar "kD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EApp (EVar "printExpr") (EVar "precPipe")) (EVar "k"))))) (DoExpr (EApp (EApp (EVar "Cat") (EVar "kD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " => ")))) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "v")))))))
(DTypeSig false "interpPartDoc" (TyFun (TyCon "InterpPart") (TyCon "Doc")))
(DFunDef false "interpPartDoc" ((PCon "InterpStr" (PVar "s"))) (EApp (EVar "text") (EApp (EVar "stringEscaped") (EVar "s"))))
(DFunDef false "interpPartDoc" ((PCon "InterpExpr" (PVar "e"))) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "inHoleRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inHoleRef")) (EVar "True"))) (DoLet false false (PVar "printed") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e"))) (DoLet false false (PVar "d") (EIf (EVar "saved") (EVar "printed") (EApp (EVar "flatDoc") (EVar "printed")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inHoleRef")) (EVar "saved"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "\\{")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString "}"))))))))
(DTypeSig false "stringEscaped" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stringEscaped" ((PVar "s")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "escSChars") (EVar "hiddenInSource")) (EApp (EVar "stringToChars") (EVar "s")))))
(DTypeSig false "sepBody" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "sepBody" ((PVar "sep") (PVar "body")) (EApp (EApp (EApp (EVar "sepBodyAt") (EVar "False")) (EVar "sep")) (EVar "body")))
(DTypeSig false "sepBodyAt" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "sepBodyAt" ((PVar "sameLine") (PVar "sep") (PVar "body")) (EApp (EApp (EVar "bracketed") (EVar "False")) (ELam (PWild) (EApp (EApp (EApp (EVar "sepBodyDoc") (EVar "sameLine")) (EVar "sep")) (EVar "body")))))
(DTypeSig false "sepBodyDoc" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "sepBodyDoc" ((PVar "sameLine") (PVar "sep") (PVar "body")) (EIf (EApp (EVar "isGuardsBody") (EVar "body")) (EApp (EVar "printExprBody") (EVar "body")) (EIf (EApp (EVar "isBareBlock") (EVar "body")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EVar "printExprBody") (EVar "body"))) (EIf (EBinOp "&&" (EApp (EVar "isKeywordBlock") (EVar "body")) (EApp (EVar "not") (EApp (EVar "commentAbove") (EVar "body")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "printExprBody") (EVar "body"))) (DoExpr (EIf (EVar "sameLine") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EBinOp "++" (EVar "sep") (ELit (LString " "))))) (EVar "b")) (EApp (EApp (EVar "Alt") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EBinOp "++" (EVar "sep") (ELit (LString " "))))) (EVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EVar "b")))))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "s") (EFieldAccess (EApp (EVar "exprSpan") (EVar "body")) "startLine")) (DoLet false false (PVar "leading") (EIf (EBinOp ">" (EVar "s") (ELit (LInt 0))) (EApp (EVar "popBefore") (EVar "s")) (EListLit))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "leading")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "leadingCommentsDoc") (EVar "leading")) (EVar "s"))) (EApp (EApp (EVar "soloDoc") (EVar "body")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "body")))))))) (EIf (EBinOp "||" (EApp (EVar "isDelimitedBody") (EVar "body")) (EApp (EVar "appHugsLast") (EVar "body"))) (EApp (EApp (EVar "Hang") (EVar "sep")) (EApp (EApp (EVar "soloDoc") (EVar "body")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "body"))))) (EIf (EVar "sameLine") (EBlock (DoLet false false (PVar "solo") (EApp (EApp (EVar "soloDoc") (EVar "body")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "body"))))) (DoLet false false (PVar "flat") (EApp (EVar "flatDoc") (EVar "solo"))) (DoExpr (EIf (EApp (EVar "docHasHardline") (EVar "flat")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EVar "group") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EVar "solo"))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EBinOp "++" (EVar "sep") (ELit (LString " "))))) (EVar "flat"))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EVar "group") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "soloDoc") (EVar "body")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "body"))))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "commentAbove" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "commentAbove" ((PVar "e")) (EBlock (DoLet false false (PVar "s") (EFieldAccess (EApp (EVar "exprSpan") (EVar "e")) "startLine")) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EUnOp "!" (EVar "noClaimRef"))) (EBinOp ">" (EVar "s") (ELit (LInt 0)))) (EApp (EApp (EVar "pendingWithin") (ELit (LInt 0))) (EBinOp "-" (EVar "s") (ELit (LInt 1))))))))
(DTypeSig false "printExprBody" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "printExprBody" ((PVar "e")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e")))
(DTypeSig false "stmtPiece" (TyFun (TyCon "DoStmt") (TyCon "Piece")))
(DFunDef false "stmtPiece" ((PVar "st")) (EMatch (EApp (EVar "stmtSpan") (EVar "st")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 1))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "printDoStmt") (EVar "st")))))))))
(DTypeSig false "printBlock" (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Doc")))
(DFunDef false "printBlock" ((PVar "stmts")) (EApp (EVar "printBlockPieces") (EApp (EApp (EVar "map") (EVar "stmtPiece")) (EVar "stmts"))))
(DTypeSig false "printBlockPieces" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc")))
(DFunDef false "printBlockPieces" ((PVar "pieces")) (EApp (EVar "indentBlock") (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EVar "pieces")))))
(DTypeSig false "letBlockPieces" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Piece")))))
(DFunDef false "letBlockPieces" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "letBlockPieces") (EVar "e")))
(DFunDef false "letBlockPieces" ((PCon "EBlock" (PVar "stmts"))) (EApp (EVar "Some") (EApp (EApp (EVar "map") (EVar "stmtPiece")) (EVar "stmts"))))
(DFunDef false "letBlockPieces" ((PCon "ELet" (PVar "site") (PVar "isf") (PVar "pat") (PVar "rhs") (PVar "body"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EVar "stmtPiece") (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "False")) (EVar "isf")) (EVar "pat")) (EVar "rhs")) (EVar "site"))) (EVar "$sec$s")))) (EApp (EVar "letBlockPieces") (EVar "body"))))
(DFunDef false "letBlockPieces" ((PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "letRecPieces") (EVar "binds"))) (ELam ((PVar "heads")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "letBlockPieces") (EVar "body"))) (ELam ((PVar "rest")) (EApp (EVar "pure") (EBinOp "++" (EVar "heads") (EVar "rest"))))))))
(DFunDef false "letBlockPieces" (PWild) (EVar "None"))
(DTypeSig false "letRecPieces" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Piece")))))
(DFunDef false "letRecPieces" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "letRecPieces" ((PCons (PCon "LetBind" (PVar "name") (PList (PCon "FunClause" (PVar "pats") (PVar "rhs"))) PWild PWild) (PVar "rest"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EApp (EApp (EVar "letRecPiece") (EVar "name")) (EVar "pats")) (EVar "rhs")) (EVar "$sec$s")))) (EApp (EVar "letRecPieces") (EVar "rest"))))
(DFunDef false "letRecPieces" (PWild) (EVar "None"))
(DTypeSig false "letRecPiece" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Piece")))))
(DFunDef false "letRecPiece" ((PVar "name") (PVar "pats") (PVar "rhs")) (EMatch (EApp (EVar "exprSpan") (EVar "rhs")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "groupLetKeyword") (EVar "pats")) (EVar "rhs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "pats")))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "rhs"))))))))))
(DTypeSig false "groupLetKeyword" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "groupLetKeyword" ((PVar "pats") (PVar "rhs")) (EMatch (ETuple (EVar "pats") (EApp (EVar "unwrapLams") (EVar "rhs"))) (arm (PTuple (PList) (PTuple (PList) PWild)) () (EApp (EVar "text") (ELit (LString "let ")))) (arm PWild () (EApp (EVar "text") (ELit (LString "let rec "))))))
(DTypeSig false "printDoStmt" (TyFun (TyCon "DoStmt") (TyCon "Doc")))
(DFunDef false "printDoStmt" ((PCon "DoBind" (PVar "pat") (PVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatNoBareOr") (EVar "pat"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " <- ")))) (EApp (EVar "printExprBody") (EVar "e")))))
(DFunDef false "printDoStmt" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "printExprBody") (EVar "e")))
(DFunDef false "printDoStmt" ((PCon "DoLet" (PVar "isMut") (PCon "False") (PVar "pat") (PVar "e") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EApp (EVar "Cat") (EIf (EVar "isMut") (EApp (EVar "text") (ELit (LString "mut "))) (EVar "Nil"))) (EApp (EApp (EVar "letBindingDoc") (EVar "pat")) (EVar "e")))))
(DFunDef false "printDoStmt" ((PCon "DoLet" (PVar "isMut") (PCon "True") (PVar "pat") (PVar "e") PWild)) (EApp (EApp (EApp (EVar "printDoLetRec") (EVar "isMut")) (EVar "pat")) (EVar "e")))
(DFunDef false "printDoStmt" ((PCon "DoAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "x"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "e"))))
(DTypeSig false "printLetBinderPat" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printLetBinderPat" ((PVar "pat")) (EIf (EApp (EVar "letBinderNeedsParens") (EVar "pat")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EVar "pat"))) (EApp (EVar "text") (ELit (LString ")"))))) (EApp (EVar "printPat") (EVar "pat"))))
(DTypeSig false "printDoLetRec" (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "printDoLetRec" ((PVar "isMut") (PCon "PVar" (PVar "f") PWild PWild) (PVar "rhs")) (EMatch (EApp (EVar "unwrapLams") (EVar "rhs")) (arm (PTuple (PList) (PVar "body")) () (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let rec ")))) (EApp (EApp (EVar "Cat") (EIf (EVar "isMut") (EApp (EVar "text") (ELit (LString "mut "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "f"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "body")))))) (arm (PTuple (PVar "args") (PVar "body")) () (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EApp (EVar "Cat") (EIf (EVar "isMut") (EApp (EVar "text") (ELit (LString "mut "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "f"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "args"))))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "body"))))))))
(DFunDef false "printDoLetRec" ((PVar "isMut") (PVar "pat") (PVar "rhs")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let rec ")))) (EApp (EApp (EVar "Cat") (EIf (EVar "isMut") (EApp (EVar "text") (ELit (LString "mut "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printLetBinderPat") (EVar "pat"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "rhs"))))))
(DTypeSig false "printELet" (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc"))))))
(DFunDef false "printELet" ((PCon "True") (PCon "PVar" (PVar "f") PWild PWild) (PVar "rhs") (PVar "e2")) (EMatch (EApp (EVar "unwrapLams") (EVar "rhs")) (arm (PTuple (PList) PWild) () (EApp (EApp (EApp (EVar "letInDoc") (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString "let rec ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ""))))) (EVar "rhs")) (EVar "e2"))) (arm (PTuple (PVar "args") (PVar "body")) () (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "f"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "args")))))) (DoExpr (EApp (EApp (EApp (EVar "letInDoc") (EVar "headD")) (EVar "body")) (EVar "e2")))))))
(DFunDef false "printELet" (PWild (PVar "pat") (PVar "e1") (PVar "e2")) (EMatch (EApp (EApp (EVar "letAnnotRhs") (EVar "pat")) (EVar "e1")) (arm (PCon "Some" (PTuple (PVar "ty") (PVar "inner"))) () (EApp (EApp (EApp (EVar "letInDoc") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printLetBinderPat") (EVar "pat"))) (EApp (EVar "annotSuffixDoc") (EVar "ty"))))) (EVar "inner")) (EVar "e2"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "letInDoc") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EVar "printLetBinderPat") (EVar "pat")))) (EVar "e1")) (EVar "e2")))))
(DTypeSig false "letBindingDoc" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "letBindingDoc" ((PVar "pat") (PVar "e")) (EMatch (EApp (EApp (EVar "letAnnotRhs") (EVar "pat")) (EVar "e")) (arm (PCon "Some" (PTuple (PVar "ty") (PVar "inner"))) () (EApp (EApp (EVar "Cat") (EApp (EVar "printLetBinderPat") (EVar "pat"))) (EApp (EApp (EVar "Cat") (EApp (EVar "annotSuffixDoc") (EVar "ty"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "inner"))))) (arm (PCon "None") () (EApp (EApp (EVar "Cat") (EApp (EVar "printLetBinderPat") (EVar "pat"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "e"))))))
(DTypeSig false "annotSuffixDoc" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "annotSuffixDoc" ((PVar "ty")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "printType") (EVar "ty"))))
(DTypeSig false "letInDoc" (TyFun (TyCon "Doc") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "letInDoc" ((PVar "headD") (PVar "rhs") (PVar "e2")) (EBlock (DoLet false false (PVar "rhsD") (EApp (EApp (EVar "closedBefore") (EVar "rhs")) (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "printExprBody") (EVar "rhs")))))) (DoLet false false (PVar "bodyD") (EApp (EApp (EVar "soloDoc") (EVar "e2")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "e2"))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EVar "rhsD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " in")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EVar "bodyD")))))))))))
(DTypeSig false "closedBefore" (TyFun (TyCon "Expr") (TyFun (TyCon "Doc") (TyCon "Doc"))))
(DFunDef false "closedBefore" ((PVar "e") (PVar "d")) (EIf (EBinOp "&&" (EApp (EVar "docHasHardline") (EVar "d")) (EApp (EVar "endsInLayoutBlock") (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")"))))) (EIf (EApp (EVar "endsIndentedWhenBroken") (EVar "e")) (EApp (EVar "bracketedWhenBroken") (EVar "d")) (EIf (EVar "otherwise") (EVar "d") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "letRecInDoc" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "letRecInDoc" ((PVar "binds") (PVar "body")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "printExprBody") (EVar "body"))) (clause ((PCons (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EMatch (EVar "clauses") (arm (PList (PCon "FunClause" (PVar "pats") (PVar "rhs"))) () (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "groupLetKeyword") (EVar "pats")) (EVar "rhs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "pats")))))) (DoLet false false (PVar "rhsD") (EApp (EApp (EVar "closedBefore") (EVar "rhs")) (EApp (EApp (EVar "withBound") (EFieldAccess (EApp (EVar "exprSpan") (EVar "body")) "startLine")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "rhs")))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EVar "rhsD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " in")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EVar "inner"))))))))))) (arm PWild () (EVar "inner")))))))) (EApp (EVar "go") (EVar "binds"))))
(DTypeSig false "printIf" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "printIf" ((PVar "c") (PVar "t") (PVar "els")) (EApp (EVar "group") (EApp (EApp (EApp (EVar "ifLadder") (EVar "c")) (EVar "t")) (EVar "els"))))
(DTypeSig false "ifLadder" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "ifLadder" ((PVar "c") (PVar "t") (PVar "els")) (EBlock (DoLet false false (PVar "condD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "condExprDoc") (EVar "c"))))) (DoLet false false (PVar "mkBranch") (ELam (PWild) (EApp (EApp (EApp (EVar "ifBranchOf") (ELit (LString "then"))) (EVar "t")) (EIf (EApp (EVar "isUnitLit") (EVar "els")) (EVar "printExprBody") (EVar "beforeElseDoc"))))) (DoLet false false (PVar "thenD") (EApp (EApp (EVar "withBound") (EFieldAccess (EApp (EVar "exprSpan") (EVar "els")) "startLine")) (EVar "mkBranch"))) (DoLet false false (PVar "elseD") (EApp (EVar "ifElsePart") (EVar "els"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "if ")))) (EApp (EApp (EVar "Cat") (EVar "condD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "Cat") (EVar "thenD")) (EVar "elseD"))))))))
(DTypeSig false "ifLetDoc" (TyFun (TyTuple (TyCon "Pat") (TyCon "Expr") (TyCon "Expr") (TyCon "Expr")) (TyCon "Doc")))
(DFunDef false "ifLetDoc" ((PTuple (PVar "p") (PVar "sc") (PVar "t") (PVar "els"))) (EBlock (DoLet false false (PVar "scD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "condExprDoc") (EVar "sc"))))) (DoLet false false (PVar "mkBranch") (ELam (PWild) (EApp (EApp (EApp (EVar "ifBranchOf") (ELit (LString "then"))) (EVar "t")) (EIf (EApp (EVar "danglesElse") (EVar "t")) (EVar "parenDoc") (EVar "printExprBody"))))) (DoLet false false (PVar "thenD") (EApp (EApp (EVar "withBound") (EFieldAccess (EApp (EVar "exprSpan") (EVar "els")) "startLine")) (EVar "mkBranch"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "if let ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatListElem") (EVar "p"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EVar "scD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "Cat") (EVar "thenD")) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "ifBranch") (ELit (LString "else"))) (EVar "els"))))))))))))
(DTypeSig false "ifElsePart" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "ifElsePart" ((PVar "els")) (EIf (EApp (EVar "isUnitLit") (EVar "els")) (EVar "Nil") (EIf (EVar "otherwise") (EMatch (EApp (EVar "stripLocE") (EVar "els")) (arm (PCon "EIf" (PVar "c2") (PVar "t2") (PVar "e2")) () (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "else ")))) (EApp (EApp (EApp (EVar "ifLadder") (EVar "c2")) (EVar "t2")) (EVar "e2"))))) (arm PWild () (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "ifBranch") (ELit (LString "else"))) (EVar "els"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ifBranch" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "ifBranch" ((PVar "kw") (PVar "b")) (EApp (EApp (EApp (EVar "ifBranchOf") (EVar "kw")) (EVar "b")) (EVar "printExprBody")))
(DTypeSig false "ifBranchOf" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyFun (TyCon "Expr") (TyCon "Doc")) (TyCon "Doc")))))
(DFunDef false "ifBranchOf" ((PVar "kw") (PVar "b") (PVar "print")) (EApp (EApp (EVar "bracketed") (EVar "False")) (ELam (PWild) (EApp (EApp (EApp (EVar "ifBranchDoc") (EVar "kw")) (EVar "b")) (EVar "print")))))
(DTypeSig false "ifBranchDoc" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyFun (TyCon "Expr") (TyCon "Doc")) (TyCon "Doc")))))
(DFunDef false "ifBranchDoc" ((PVar "kw") (PVar "b") (PVar "print")) (EIf (EApp (EVar "isBareBlock") (EVar "b")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "kw"))) (EApp (EVar "printExprBody") (EVar "b"))) (EIf (EBinOp "&&" (EApp (EVar "isKeywordBlock") (EVar "b")) (EApp (EVar "not") (EApp (EVar "commentAbove") (EVar "b")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "kw"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printExprBody") (EVar "b")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "kw"))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "soloDoc") (EVar "b")) (ELam (PWild) (EApp (EVar "print") (EVar "b"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "beforeElseDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "beforeElseDoc" ((PVar "b")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "printExprBody") (EVar "b"))) (DoExpr (EIf (EApp (EVar "danglesElse") (EVar "b")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "FlatAlt") (EVar "Nil")) (EApp (EVar "text") (ELit (LString "("))))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EApp (EVar "FlatAlt") (EVar "Nil")) (EApp (EVar "text") (ELit (LString ")")))))) (EVar "d")))))
(DTypeSig false "printMatch" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Doc"))))
(DFunDef false "printMatch" ((PVar "sc") (PVar "arms")) (EBlock (DoLet false false (PCon "Span" (PVar "s") PWild (PVar "en") PWild) (EApp (EVar "exprSpan") (EVar "sc"))) (DoLet false false (PVar "mk") (ELam (PWild) (EApp (EVar "matchScrutineeDoc") (EVar "sc")))) (DoLet false false (PVar "scD") (EIf (EApp (EVar "isDelimitedBody") (EVar "sc")) (EApp (EApp (EVar "withinBrackets") (EVar "en")) (EVar "mk")) (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EApp (EVar "withBound") (EVar "s")) (EVar "mk")))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "match ")))) (EApp (EApp (EVar "Cat") (EVar "scD")) (EApp (EVar "printMatchArms") (EVar "arms")))))))
(DTypeSig false "matchScrutineeDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "matchScrutineeDoc" ((PVar "sc")) (EBlock (DoLet false false (PVar "d") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "sc"))) (DoLet false false (PVar "wrapped") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")")))))) (DoExpr (EIf (EBinOp ">=" (EApp (EVar "exprPrec") (EVar "sc")) (EVar "precAtom")) (EVar "d") (EIf (EApp (EVar "docHasHardline") (EVar "d")) (EIf (EApp (EVar "appHugsLast") (EVar "sc")) (EApp (EApp (EVar "Alt") (EVar "d")) (EVar "wrapped")) (EIf (EApp (EVar "isDelimitedBody") (EVar "sc")) (EVar "d") (EVar "wrapped"))) (EBlock (DoLet false false (PVar "flat") (EApp (EVar "renderFlat") (EVar "d"))) (DoExpr (EIf (EApp (EVar "hugsPerLineLiteral") (EVar "sc")) (EApp (EApp (EApp (EVar "AltBelow") (EBinOp "+" (EApp (EVar "stringLength") (ELit (LString "match "))) (EApp (EVar "stringLength") (EVar "flat")))) (EApp (EVar "text") (EVar "flat"))) (EApp (EApp (EVar "Alt") (EVar "d")) (EVar "wrapped"))) (EApp (EApp (EVar "Alt") (EApp (EVar "text") (EVar "flat"))) (EVar "wrapped"))))))))))
(DTypeSig false "armPiece" (TyFun (TyCon "Arm") (TyCon "Piece")))
(DFunDef false "armPiece" ((PVar "arm")) (EMatch (EApp (EVar "armSpan") (EVar "arm")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 0))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "matchArmDoc") (EVar "arm")))))))))
(DTypeSig false "printMatchArms" (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Doc")))
(DFunDef false "printMatchArms" ((PVar "arms")) (EApp (EVar "indentBlock") (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EApp (EApp (EVar "map") (EVar "armPiece")) (EVar "arms"))))))
(DTypeSig false "matchArmDoc" (TyFun (TyCon "Arm") (TyCon "Doc")))
(DFunDef false "matchArmDoc" ((PCon "Arm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PVar "guardsD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "matchGuardsDoc") (EVar "guards"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "printPatArm") (EVar "pat"))) (EApp (EApp (EVar "Cat") (EVar "guardsD")) (EApp (EVar "armBodyDoc") (EVar "body")))))))
(DTypeSig false "armBodyDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "armBodyDoc" ((PVar "body")) (EMatch (EApp (EVar "stripLocE") (EVar "body")) (arm (PCon "ELetGroup" (PVar "binds") (PVar "inner")) () (EApp (EApp (EVar "whereArmDoc") (EVar "binds")) (EVar "inner"))) (arm PWild () (EApp (EApp (EVar "sepBody") (ELit (LString " =>"))) (EVar "body")))))
(DTypeSig false "whereArmDoc" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "whereArmDoc" ((PVar "binds") (PVar "inner")) (EBlock (DoLet false false (PVar "bodyD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "printExprBody") (EVar "inner"))))) (DoExpr (EMatch (EApp (EVar "exprSpan") (EVar "inner")) (arm (PCon "Span" PWild PWild (PVar "en") (PVar "ec")) () (EBlock (DoLet false false (PVar "trailDoc") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EVar "LineComment") (EApp (EVar "pcText") (EVar "c"))))) (EApp (EApp (EVar "popTrailingAt") (EVar "en")) (EVar "ec"))))) (DoLet false false (PVar "headD") (EIf (EApp (EVar "not") (EApp (EVar "docHasHardline") (EVar "bodyD"))) (EApp (EVar "text") (EBinOp "++" (ELit (LString " => ")) (EApp (EVar "renderFlat") (EVar "bodyD")))) (EIf (EApp (EVar "endsInLayoutBlock") (EVar "inner")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " => (")))) (EApp (EApp (EVar "Cat") (EVar "bodyD")) (EApp (EVar "text") (ELit (LString ")"))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " => ")))) (EVar "bodyD"))))) (DoExpr (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " where")))) (EApp (EApp (EVar "Cat") (EVar "trailDoc")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EVar "letGroupClauses") (EVar "binds")))))))))))))
(DTypeSig false "matchGuardsDoc" (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Doc")))
(DFunDef false "matchGuardsDoc" ((PList)) (EVar "Nil"))
(DFunDef false "matchGuardsDoc" ((PVar "guards")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " if ")))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "guardDoc")) (EVar "guards")))))
(DTypeSig false "guardDoc" (TyFun (TyCon "Guard") (TyCon "Doc")))
(DFunDef false "guardDoc" ((PCon "GBool" (PVar "g"))) (EApp (EApp (EVar "printExpr") (EVar "precPipe")) (EVar "g")))
(DFunDef false "guardDoc" ((PCon "GBind" (PVar "gp") (PVar "g"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatNoBareOr") (EVar "gp"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " <- ")))) (EApp (EApp (EVar "printExpr") (EVar "precPipe")) (EVar "g")))))
(DTypeSig false "condExprDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "condExprDoc" ((PVar "c")) (EMatch (EApp (EVar "stripLocE") (EVar "c")) (arm (PCon "EMatch" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "EIf" PWild PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "ELet" PWild PWild PWild PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "ELetGroup" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "EAnnot" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "EDo" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "ELam" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm PWild () (EApp (EApp (EVar "closedBefore") (EVar "c")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "c"))))))
(DTypeSig false "guardArmPiece" (TyFun (TyCon "GuardArm") (TyCon "Piece")))
(DFunDef false "guardArmPiece" ((PVar "arm")) (EMatch (EApp (EVar "guardArmSpan") (EVar "arm")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "guardArmDoc") (EVar "arm")))))))
(DTypeSig false "printGuardArms" (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyCon "Doc")))
(DFunDef false "printGuardArms" ((PVar "arms")) (EApp (EVar "indentBlock") (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EApp (EApp (EVar "map") (EVar "guardArmPiece")) (EVar "arms"))))))
(DTypeSig false "guardArmDoc" (TyFun (TyCon "GuardArm") (TyCon "Doc")))
(DFunDef false "guardArmDoc" ((PCon "GuardArm" (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PVar "hd") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "| ")))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EVar "map") (EVar "guardDoc")) (EVar "guards"))))))) (DoExpr (EApp (EApp (EVar "Cat") (EVar "hd")) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "body"))))))
(DTypeSig false "printBinOp" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "printBinOp" ((PVar "e")) (EBlock (DoLet false false (PVar "op") (EApp (EVar "topOp") (EVar "e"))) (DoLet false false (PVar "prec") (EApp (EVar "binopPrec") (EVar "op"))) (DoExpr (EIf (EBinOp "==" (EVar "op") (ELit (LString ":="))) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" PWild (PVar "l") (PVar "r") PWild) () (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EBinOp "+" (EVar "precAssign") (ELit (LInt 1)))) (EVar "l"))) (EApp (EApp (EVar "sepBody") (ELit (LString " :="))) (EVar "r")))) (arm PWild () (EVar "Nil"))) (EBlock (DoLet false false (PVar "ra") (EApp (EVar "isRightAssoc") (EVar "op"))) (DoLet false false (PVar "headPrec") (EIf (EVar "ra") (EBinOp "+" (EVar "prec") (ELit (LInt 1))) (EVar "prec"))) (DoLet false false (PVar "rightPrec") (EBinOp "+" (EVar "prec") (ELit (LInt 1)))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "collectChain") (EVar "prec")) (EListLit)) (EVar "e")) (arm (PTuple (PVar "head") (PVar "rights")) () (EBlock (DoLet false false (PVar "headPiece") (EMatch (EApp (EVar "exprSpan") (EVar "head")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "printOperand") (EVar "headPrec")) (EVar "head"))))))) (DoLet false false (PVar "ps") (EBinOp "::" (EVar "headPiece") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EApp (EVar "rightPiece") (EVar "rightPrec")) (EVar "r")))) (EVar "rights")))) (DoLet false false (PVar "outs") (EApp (EApp (EVar "pieceDocs") (EVar "noSep")) (EVar "ps"))) (DoExpr (EApp (EVar "group") (EApp (EVar "nest") (EApp (EVar "joinLine") (EVar "outs"))))))))))))))
(DTypeSig false "rightPiece" (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "String") (TyCon "Expr")) (TyCon "Piece"))))
(DFunDef false "rightPiece" ((PVar "rightPrec") (PTuple (PVar "o") (PVar "r"))) (EMatch (EApp (EVar "exprSpan") (EVar "r")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "o"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "printOperand") (EVar "rightPrec")) (EVar "r")))))))))
(DTypeSig false "printOperand" (TyFun (TyCon "Int") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "printOperand" ((PVar "prec") (PVar "e")) (EApp (EApp (EVar "printExpr") (EVar "prec")) (EVar "e")))
(DTypeSig false "printAppSpine" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "printAppSpine" ((PVar "e")) (EMatch (EApp (EApp (EVar "collectApp") (EListLit)) (EVar "e")) (arm (PTuple (PVar "head") (PList)) () (EApp (EApp (EVar "printExpr") (EVar "precApp")) (EVar "head"))) (arm (PTuple (PVar "head") (PVar "args")) () (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "head"))) (DoLet false false (PVar "ps") (EApp (EApp (EVar "argPiecesIndexed") (EVar "head")) (EVar "args"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "appHugsLast") (EVar "e")) (EApp (EVar "not") (EApp (EVar "anyCommented") (EVar "ps")))) (EBlock (DoLet false false (PVar "initOuts") (EApp (EApp (EVar "pieceDocs") (EVar "noSep")) (EApp (EApp (EVar "argPiecesIndexed") (EVar "head")) (EApp (EVar "initList") (EVar "args"))))) (DoLet false false (PVar "initDocs") (EApp (EApp (EVar "map") (EVar "pieceOutDoc")) (EVar "initOuts"))) (DoExpr (EMatch (EApp (EVar "last") (EVar "args")) (arm (PCon "Some" (PVar "lastArg")) () (EMatch (EApp (EApp (EApp (EVar "lastArgDocs") (EVar "head")) (EApp (EApp (EVar "argBefore") (EVar "head")) (EVar "args"))) (EVar "lastArg")) (arm (PTuple (PVar "openD") (PVar "closedD")) () (EBlock (DoLet false false (PVar "explode") (EApp (EVar "group") (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EApp (EVar "argLines") (EVar "head")) (EVar "args")) (EBinOp "++" (EVar "initDocs") (EListLit (EVar "closedD")))))))) (DoLet false false (PVar "hug") (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "Whole") (EVar "d"))))) (EVar "initDocs")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EVar "openD"))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Alt") (EVar "hug")) (EVar "explode")))))))) (arm (PCon "None") () (EVar "headD"))))) (EBlock (DoLet false false (PVar "outs") (EApp (EApp (EVar "pieceDocs") (EVar "noSep")) (EVar "ps"))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EApp (EVar "argLines") (EVar "head")) (EVar "args")) (EApp (EApp (EVar "map") (EVar "pieceOutDoc")) (EVar "outs"))))))))))))))
(DTypeSig false "argLines" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc")))))
(DFunDef false "argLines" ((PVar "head") (PVar "args") (PVar "docs")) (ELetGroup ((lgb "freeLines" (clause () (EUnOp "!" (EVar "bracketedRef")))) (lgb "tight" (clause ((PVar "arg")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "freeLines")) (EApp (EVar "isTightNegLitArg") (EVar "arg"))) (EApp (EVar "not") (EApp (EVar "headIsNumericHead") (EApp (EVar "stripLocE") (EVar "head"))))))) (lgb "argLine" (clause ((PVar "arg") (PVar "d")) (EApp (EApp (EVar "Cat") (EIf (EApp (EVar "tight") (EVar "arg")) (EApp (EVar "text") (ELit (LString " "))) (EVar "Line"))) (EVar "d"))))) (EApp (EVar "concatD") (EApp (EApp (EApp (EVar "zipWith") (EVar "argLine")) (EVar "args")) (EVar "docs")))))
(DTypeSig false "lastArgDocs" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyTuple (TyCon "Doc") (TyCon "Doc"))))))
(DFunDef false "lastArgDocs" ((PVar "head") (PVar "before") (PVar "arg")) (EMatch (EApp (EVar "stripLocE") (EVar "arg")) (arm (PCon "ELam" (PVar "pats") (PVar "body")) () (EBlock (DoLet false false (PVar "patsD") (EApp (EVar "lamParamsDoc") (EVar "pats"))) (DoLet false false (PVar "bodyPart") (EApp (EApp (EVar "sepBody") (ELit (LString " =>"))) (EVar "body"))) (DoLet false false (PVar "openD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "patsD")) (EApp (EApp (EVar "Cat") (EApp (EVar "openBody") (EVar "bodyPart"))) (EApp (EVar "text") (ELit (LString ")"))))))) (DoLet false false (PVar "closedD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "patsD")) (EApp (EApp (EVar "Cat") (EVar "bodyPart")) (EApp (EVar "text") (ELit (LString ")"))))))) (DoExpr (ETuple (EVar "openD") (EVar "closedD"))))) (arm PWild () (EBlock (DoLet false false (PVar "d") (EApp (EApp (EApp (EVar "appArgDoc") (EVar "head")) (EVar "before")) (EVar "arg"))) (DoExpr (ETuple (EApp (EVar "openDoc") (EVar "d")) (EVar "d")))))))
(DTypeSig false "openBody" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "openBody" ((PCon "Cat" (PVar "s") (PCon "Group" (PVar "g")))) (EApp (EApp (EVar "Cat") (EVar "s")) (EVar "g")))
(DFunDef false "openBody" ((PCon "Hang" (PVar "sep") (PVar "d"))) (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d")))
(DFunDef false "openBody" ((PVar "d")) (EVar "d"))
(DTypeSig false "openDoc" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "openDoc" ((PCon "Group" (PVar "d"))) (EVar "d"))
(DFunDef false "openDoc" ((PCon "Cat" (PCon "Text" (PLit (LString "("))) (PCon "Cat" (PCon "Group" (PVar "d")) (PCon "Text" (PLit (LString ")")))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "openDoc" ((PCon "Cat" (PCon "Text" (PLit (LString "("))) (PCon "Cat" (PVar "d") (PCon "Text" (PLit (LString ")")))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "openDoc" ((PVar "d")) (EVar "d"))
(DTypeSig false "argPieceAt" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Piece")))))
(DFunDef false "argPieceAt" ((PVar "head") (PVar "before") (PVar "arg")) (EMatch (EApp (EVar "exprSpan") (EVar "arg")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EApp (EVar "appArgDoc") (EVar "head")) (EVar "before")) (EVar "arg")))))))
(DTypeSig false "argPiecesIndexed" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "Piece")))))
(DFunDef false "argPiecesIndexed" ((PVar "head") (PVar "args")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "before") (PCons (PVar "a") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "argPieceAt") (EVar "head")) (EVar "before")) (EVar "a")) (EApp (EApp (EVar "go") (EVar "a")) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "head")) (EVar "args"))))
(DTypeSig false "appArgDoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "appArgDoc" ((PVar "head") (PVar "before") (PVar "x")) (EIf (EApp (EApp (EVar "ctorArgNeedsParens") (EVar "before")) (EVar "x")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "x"))) (EApp (EVar "text") (ELit (LString ")"))))) (EIf (EBinOp "&&" (EApp (EVar "isTightNegLitArg") (EVar "x")) (EApp (EVar "not") (EApp (EVar "headIsNumericHead") (EApp (EVar "stripLocE") (EVar "head"))))) (EApp (EApp (EVar "printExprRaw") (EVar "None")) (EApp (EVar "stripLocE") (EVar "x"))) (EIf (EApp (EVar "isTightDerefArg") (EVar "x")) (EApp (EApp (EVar "printExprRaw") (EVar "None")) (EApp (EVar "stripLocE") (EVar "x"))) (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "x"))))))
(DTypeSig true "printDefRhs" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "printDefRhs" ((PVar "body")) (EMatch (EApp (EVar "stripLocE") (EVar "body")) (arm (PCon "EGuards" (PVar "arms")) () (EApp (EVar "printGuardArms") (EVar "arms"))) (arm (PCon "ELetGroup" (PVar "binds") (PVar "inner")) () (EApp (EApp (EVar "printWhere") (EVar "binds")) (EVar "inner"))) (arm PWild () (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "body")))))
(DTypeSig false "printWhere" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "printWhere" ((PVar "binds") (PVar "inner")) (EBlock (DoLet false false (PVar "whereLine") (EApp (EApp (EVar "whereKeywordLine") (EVar "binds")) (EVar "inner"))) (DoLet false false (PVar "bodyD") (EApp (EApp (EVar "withBound") (EVar "whereLine")) (ELam (PWild) (EIf (EApp (EVar "isGuardsBody") (EVar "inner")) (EApp (EVar "printGuardArms") (EApp (EVar "guardArmsOf") (EVar "inner"))) (EApp (EApp (EApp (EVar "sepBodyAt") (EVar "True")) (ELit (LString " ="))) (EVar "inner")))))) (DoLet false false (PVar "above") (EIf (EBinOp ">" (EVar "whereLine") (ELit (LInt 0))) (EApp (EVar "popBefore") (EVar "whereLine")) (EListLit))) (DoLet false false (PVar "aboveD") (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (EApp (EVar "pcText") (EVar "c")))))) (EVar "above")))) (DoExpr (EApp (EApp (EVar "Cat") (EVar "bodyD")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "aboveD")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "where")))) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EVar "letGroupClauses") (EVar "binds")))))))))))
(DTypeSig false "whereKeywordLine" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Int"))))
(DFunDef false "whereKeywordLine" ((PCons (PCon "LetBind" PWild (PCons (PVar "clause") PWild) PWild PWild) PWild) (PVar "inner")) (EMatch (ETuple (EApp (EVar "clauseSpan") (EVar "clause")) (EApp (EVar "exprSpan") (EVar "inner"))) (arm (PTuple (PCon "Span" (PVar "s") (PVar "sc") PWild PWild) (PCon "Span" PWild PWild (PVar "bodyEnd") PWild)) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 3))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "first") (PVar "firstCol")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 5))) (EVar "first")) (EVar "firstCol")) (arm (PTuple (PVar "line") (PVar "col")) () (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "first") (ELit (LInt 0))) (EBinOp "&&" (EBinOp "==" (EVar "line") (EVar "first")) (EBinOp "==" (EVar "col") (EVar "firstCol")))) (EBinOp "<" (EVar "line") (EVar "bodyEnd"))) (ELit (LInt 0)) (EVar "line")))))))))
(DFunDef false "whereKeywordLine" (PWild PWild) (ELit (LInt 0)))
(DTypeSig false "letGroupClauses" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Doc")))
(DFunDef false "letGroupClauses" ((PVar "bindings")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EApp (EVar "clausePieces") (EVar "bindings"))))))
(DTypeSig false "clausePieces" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyCon "Piece"))))
(DFunDef false "clausePieces" ((PList)) (EListLit))
(DFunDef false "clausePieces" ((PCons (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EApp (EApp (EVar "clausePiece") (EVar "name")) (EVar "c")))) (EVar "clauses")) (EApp (EVar "clausePieces") (EVar "rest"))))
(DTypeSig false "clausePiece" (TyFun (TyCon "String") (TyFun (TyCon "FunClause") (TyCon "Piece"))))
(DFunDef false "clausePiece" ((PVar "name") (PCon "FunClause" (PVar "pats") (PVar "rhs"))) (EMatch (EApp (EVar "clauseSpan") (EApp (EApp (EVar "FunClause") (EVar "pats")) (EVar "rhs"))) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 3))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "name")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "rhs"))))))))))
(DTypeSig true "defHeader" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Doc"))))
(DFunDef false "defHeader" ((PVar "n") (PVar "pats")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EVar "concatD") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "pats")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "stripLocE" false) (mem "Loc" false) (mem "Ty" false) (mem "Pat" true) (mem "Guard" true) (mem "Arm" true) (mem "DoStmt" true) (mem "InterpPart" true) (mem "GuardArm" true) (mem "FieldAssign" true) (mem "Section" true) (mem "FunClause" true) (mem "LetBind" true) (mem "Expr" true))))
(DUse false (UseGroup ("list") ((mem "last" false) (mem "zipWith" false))))
(DUse false (UseGroup ("support" "char") ((mem "hiddenInSource" false))))
(DUse false (UseGroup ("support" "util") ((mem "u64HalvesHex" false) (mem "isNonEmptyL" false) (mem "initList" false))))
(DUse false (UseGroup ("tools" "printer_comments") ((mem "pcText" false) (mem "popBefore" false) (mem "popTrailingAt" false) (mem "withBound" false) (mem "withinBrackets" false) (mem "noClaimRef" false) (mem "noClaimDoc" false) (mem "pendingWithin" false))))
(DUse false (UseGroup ("tools" "printer_doc") ((mem "Doc" true) (mem "text" false) (mem "group" false) (mem "nest" false) (mem "sepBy" false) (mem "concatD" false) (mem "indentBlock" false) (mem "hangInline" false) (mem "flatDoc" false) (mem "renderFlat" false) (mem "docHasHardline" false))))
(DUse false (UseGroup ("tools" "printer_literals") ((mem "escSChars" false) (mem "printLit" false))))
(DUse false (UseGroup ("tools" "printer_patterns") ((mem "printPat" false) (mem "printPatAtom" false) (mem "lamParamsDoc" false) (mem "printPatNoBareOr" false) (mem "printPatListElem" false) (mem "printPatArm" false))))
(DUse false (UseGroup ("tools" "printer_pieces") ((mem "Piece" true) (mem "pieceOutDoc" false) (mem "pieceDocs" false) (mem "pieceDocsHard" false) (mem "leadingCommentsDoc" false) (mem "noSep" false) (mem "soloDoc" false) (mem "joinHard" false) (mem "joinLine" false) (mem "anyCommented" false) (mem "bracketedRef" false) (mem "bracketed" false) (mem "delimitedPieces" false) (mem "filledDocs" false) (mem "bracedPieces" false) (mem "bracedAfter" false) (mem "inHoleRef" false) (mem "literalForced" false))))
(DUse false (UseGroup ("tools" "printer_precedence") ((mem "precTop" false) (mem "precAssign" false) (mem "precPipe" false) (mem "precInfix" false) (mem "precApp" false) (mem "precUnary" false) (mem "precPostfix" false) (mem "precAtom" false) (mem "binopPrec" false) (mem "isRightAssoc" false) (mem "exprPrec" false))))
(DUse false (UseGroup ("tools" "printer_shapes") ((mem "isKeywordBlock" false) (mem "ifLetParts" false) (mem "isBareBlock" false) (mem "isGuardsBody" false) (mem "isUnitLit" false) (mem "isDelimitedBody" false) (mem "appHugsLast" false) (mem "isFillable" false) (mem "startsWithMinus" false) (mem "endsWithBrace" false) (mem "dottedAssigns" false) (mem "looserThanPipe" false) (mem "letBinderNeedsParens" false) (mem "letAnnotRhs" false) (mem "endsIndentedWhenBroken" false) (mem "unwrapLams" false) (mem "danglesElse" false) (mem "hugsPerLineLiteral" false) (mem "endsInLayoutBlock" false) (mem "topOp" false) (mem "collectChain" false) (mem "argBefore" false) (mem "ctorArgNeedsParens" false) (mem "isTightDerefArg" false) (mem "isTightNegLitArg" false) (mem "headIsNumericHead" false) (mem "collectApp" false) (mem "guardArmsOf" false))))
(DUse false (UseGroup ("tools" "printer_spans") ((mem "Span" true) (mem "exprSpan" false) (mem "kvSpan" false) (mem "clauseSpan" false) (mem "armSpan" false) (mem "guardArmSpan" false) (mem "stmtSpan" false) (mem "unitStartAt" false))))
(DUse false (UseGroup ("tools" "printer_types") ((mem "printType" false))))
(DTypeSig false "exprPiece" (TyFun (TyCon "Expr") (TyCon "Piece")))
(DFunDef false "exprPiece" ((PVar "e")) (EMatch (EApp (EVar "exprSpan") (EVar "e")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e")))))))
(DTypeSig false "collectionDoc" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyCon "Doc"))))))
(DFunDef false "collectionDoc" ((PVar "open_") (PVar "close_") (PVar "loc") (PVar "es")) (EBlock (DoLet false false (PVar "forced") (EApp (EVar "literalForced") (EVar "loc"))) (DoLet false false (PVar "ps") (EApp (EApp (EMethodRef "map") (EVar "exprPiece")) (EVar "es"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "forced")) (EApp (EVar "isFillable") (EVar "es"))) (EApp (EVar "not") (EApp (EVar "anyCommented") (EVar "ps")))) (EApp (EApp (EApp (EVar "filledDocs") (EVar "open_")) (EVar "close_")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e")))) (EVar "es"))) (EApp (EApp (EApp (EApp (EVar "delimitedPieces") (EVar "open_")) (EVar "close_")) (EVar "forced")) (EVar "ps"))))))
(DTypeSig true "printExpr" (TyFun (TyCon "Int") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "printExpr" ((PVar "minPrec") (PVar "e")) (EIf (EBinOp "<" (EApp (EVar "exprPrec") (EVar "e")) (EVar "minPrec")) (EApp (EVar "parenDoc") (EVar "e")) (EApp (EApp (EVar "printExprRaw") (EVar "None")) (EVar "e"))))
(DTypeSig false "parenDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "parenDoc" ((PVar "e")) (EBlock (DoLet false false (PVar "d") (EMatch (EApp (EVar "ifLetParts") (EVar "e")) (arm (PCon "Some" (PVar "parts")) () (EApp (EVar "group") (EApp (EVar "ifLetDoc") (EVar "parts")))) (arm (PCon "None") () (EApp (EApp (EVar "printExprRaw") (EVar "None")) (EVar "e"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")"))))))))
(DTypeSig false "bracketedWhenBroken" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "bracketedWhenBroken" ((PVar "d")) (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "FlatAlt") (EApp (EVar "text") (ELit (LString "(")))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EApp (EVar "FlatAlt") (EApp (EVar "text") (ELit (LString ")")))) (EVar "Nil"))))))
(DTypeSig false "doKeyword" (TyFun (TyCon "Bool") (TyCon "String")))
(DFunDef false "doKeyword" ((PCon "True")) (ELit (LString "defer")))
(DFunDef false "doKeyword" ((PCon "False")) (ELit (LString "do")))
(DTypeSig false "printExprRaw" (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "printExprRaw" (PWild (PCon "ELit" (PVar "l"))) (EApp (EVar "printLit") (EVar "l")))
(DFunDef false "printExprRaw" (PWild (PCon "ENumLit" (PVar "n") PWild (PVar "lx"))) (EApp (EVar "text") (EIf (EBinOp "==" (EVar "lx") (ELit (LString ""))) (EApp (EVar "intToString") (EVar "n")) (EVar "lx"))))
(DFunDef false "printExprRaw" (PWild (PCon "EWideLit" (PVar "hi") (PVar "lo") PWild (PVar "lx"))) (EApp (EVar "text") (EIf (EBinOp "==" (EVar "lx") (ELit (LString ""))) (EBinOp "++" (ELit (LString "0x")) (EApp (EApp (EVar "u64HalvesHex") (EVar "hi")) (EVar "lo"))) (EVar "lx"))))
(DFunDef false "printExprRaw" (PWild (PCon "EVar" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "ERef" (PVar "n") PWild)) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EMethodRef" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EDictApp" (PVar "n"))) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EApp" (PVar "f") (PVar "x"))) (EApp (EVar "printAppSpine") (EApp (EApp (EVar "EApp") (EVar "f")) (EVar "x"))))
(DFunDef false "printExprRaw" (PWild (PCon "ELam" (PVar "pats") (PVar "body"))) (EApp (EApp (EVar "Cat") (EApp (EVar "lamParamsDoc") (EVar "pats"))) (EApp (EApp (EVar "sepBody") (ELit (LString " =>"))) (EVar "body"))))
(DFunDef false "printExprRaw" (PWild (PAs "e" (PCon "ELet" PWild (PVar "isf") (PVar "pat") (PVar "rhs") (PVar "e2")))) (EMatch (EApp (EVar "letBlockPieces") (EVar "e")) (arm (PCon "Some" (PVar "pieces")) () (EApp (EVar "printBlockPieces") (EVar "pieces"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "printELet") (EVar "isf")) (EVar "pat")) (EVar "rhs")) (EVar "e2")))))
(DFunDef false "printExprRaw" (PWild (PAs "e" (PCon "ELetGroup" (PVar "bindings") (PVar "body")))) (EMatch (EApp (EVar "letBlockPieces") (EVar "e")) (arm (PCon "Some" (PVar "pieces")) () (EApp (EVar "printBlockPieces") (EVar "pieces"))) (arm (PCon "None") () (EApp (EApp (EVar "letRecInDoc") (EVar "bindings")) (EVar "body")))))
(DFunDef false "printExprRaw" (PWild (PCon "EIf" (PVar "c") (PVar "t") (PVar "e"))) (EApp (EApp (EApp (EVar "printIf") (EVar "c")) (EVar "t")) (EVar "e")))
(DFunDef false "printExprRaw" (PWild (PCon "EBinOp" (PVar "op") (PVar "l") (PVar "r") (PVar "rf"))) (EApp (EVar "printBinOp") (EApp (EApp (EApp (EApp (EVar "EBinOp") (EVar "op")) (EVar "l")) (EVar "r")) (EVar "rf"))))
(DFunDef false "printExprRaw" (PWild (PCon "EUnOp" (PVar "op") (PVar "e") PWild)) (EIf (EBinOp "||" (EApp (EVar "startsWithMinus") (EVar "e")) (EBinOp "&&" (EBinOp "==" (EVar "op") (ELit (LString "!"))) (EApp (EVar "isTightDerefArg") (EVar "e")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precUnary")) (EVar "e"))) (EApp (EVar "text") (ELit (LString ")")))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EApp (EVar "printExpr") (EVar "precUnary")) (EVar "e")))))
(DFunDef false "printExprRaw" (PWild (PCon "EFieldAccess" (PVar "e") (PVar "f") PWild)) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString ".")))) (EApp (EVar "text") (EVar "f")))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "ERecordCreate" (PVar "n") PWild (PVar "fs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EApp (EVar "bracedPieces") (ELit (LString "{"))) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EMethodRef "map") (EVar "fieldAssignPiece")) (EVar "fs"))))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "ERecordUpdate" (PVar "e") (PVar "fs") PWild)) (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "{ ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "updateBaseDoc") (EVar "e"))) (EApp (EVar "text") (ELit (LString " |")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "updatePieces") (EVar "headD")) (EVar "loc")) (EVar "e")) (EVar "fs")))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EVariantUpdate" (PVar "c") PWild (PVar "e") (PVar "fs"))) (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "c"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " { ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "updateBaseDoc") (EVar "e"))) (EApp (EVar "text") (ELit (LString " |"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "updatePieces") (EVar "headD")) (EVar "loc")) (EVar "e")) (EVar "fs")))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EArrayLit" (PVar "es"))) (EApp (EApp (EApp (EApp (EVar "collectionDoc") (ELit (LString "[|"))) (ELit (LString "|]"))) (EVar "loc")) (EVar "es")))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EListLit" (PVar "es"))) (EApp (EApp (EApp (EApp (EVar "collectionDoc") (ELit (LString "["))) (ELit (LString "]"))) (EVar "loc")) (EVar "es")))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EMapLit" (PVar "n") (PVar "kvs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EApp (EVar "bracedPieces") (ELit (LString "{"))) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EMethodRef "map") (EVar "mapKvPiece")) (EVar "kvs"))))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "ESetLit" (PVar "n") (PVar "es"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EApp (EVar "bracedPieces") (ELit (LString "{"))) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EMethodRef "map") (EVar "setElemPiece")) (EVar "es"))))))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "ETuple" (PVar "es"))) (EApp (EApp (EApp (EApp (EVar "delimitedPieces") (ELit (LString "("))) (ELit (LString ")"))) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EMethodRef "map") (EVar "exprPiece")) (EVar "es"))))
(DFunDef false "printExprRaw" (PWild (PCon "EIndex" (PVar "e") (PVar "i"))) (EApp (EApp (EVar "Cat") (EApp (EVar "indexedDoc") (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "[")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "i"))) (EApp (EVar "text") (ELit (LString "]")))))))
(DFunDef false "printExprRaw" (PWild (PCon "EMatch" (PVar "sc") (PVar "arms"))) (EMatch (EApp (EVar "ifLetParts") (EApp (EApp (EVar "EMatch") (EVar "sc")) (EVar "arms"))) (arm (PCon "Some" (PVar "parts")) () (EApp (EVar "bracketedWhenBroken") (EApp (EVar "ifLetDoc") (EVar "parts")))) (arm (PCon "None") () (EApp (EApp (EVar "printMatch") (EVar "sc")) (EVar "arms")))))
(DFunDef false "printExprRaw" (PWild (PCon "EGuards" (PVar "arms"))) (EApp (EVar "printGuardArms") (EVar "arms")))
(DFunDef false "printExprRaw" (PWild (PCon "ESection" (PCon "SecBare" (PVar "op") PWild))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printExprRaw" (PWild (PCon "ESection" (PCon "SecRight" (PVar "op") (PVar "e") PWild))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e"))) (EApp (EVar "text") (ELit (LString ")"))))))))
(DFunDef false "printExprRaw" (PWild (PCon "ESection" (PCon "SecLeft" (PVar "e") (PVar "op") PWild))) (EBlock (DoLet false false (PVar "prec") (EIf (EApp (EVar "isRightAssoc") (EVar "op")) (EBinOp "+" (EApp (EVar "binopPrec") (EVar "op")) (ELit (LInt 1))) (EApp (EVar "binopPrec") (EVar "op")))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "prec")) (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EVar "text") (ELit (LString " _)"))))))))))
(DFunDef false "printExprRaw" (PWild (PCon "EAsPat" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "x"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "@")))) (EApp (EApp (EVar "printExpr") (EVar "precAtom")) (EVar "e")))))
(DFunDef false "printExprRaw" (PWild (PCon "EOrPat" (PVar "es"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString " | ")))) (EApp (EApp (EMethodRef "map") (EApp (EVar "printExpr") (EVar "precTop"))) (EVar "es")))) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "printExprRaw" (PWild (PCon "EBlock" (PVar "stmts"))) (EApp (EVar "printBlock") (EVar "stmts")))
(DFunDef false "printExprRaw" (PWild (PCon "EDo" (PVar "d") (PVar "stmts"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EApp (EVar "doKeyword") (EVar "d")))) (EApp (EVar "printBlock") (EVar "stmts"))))
(DFunDef false "printExprRaw" (PWild (PCon "EAnnot" (PVar "e") (PVar "t"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precAssign")) (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "printType") (EVar "t")))))
(DFunDef false "printExprRaw" (PWild (PCon "EHeadAnnot" (PVar "e") PWild)) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e")))
(DFunDef false "printExprRaw" (PWild (PCon "EInfix" (PVar "op") (PVar "l") (PVar "r"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EBinOp "+" (EVar "precInfix") (ELit (LInt 1)))) (EVar "l"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " `")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "op"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "` ")))) (EApp (EApp (EVar "printExpr") (EBinOp "+" (EVar "precInfix") (ELit (LInt 1)))) (EVar "r")))))))
(DFunDef false "printExprRaw" (PWild (PCon "EStringInterp" (PVar "parts"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "\"")))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (EVar "interpPartDoc")) (EVar "parts")))) (EApp (EVar "text") (ELit (LString "\""))))))
(DFunDef false "printExprRaw" (PWild (PCon "ERangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "[")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "closedBefore") (EVar "lo")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "lo")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EIf (EVar "incl") (ELit (LString "..=")) (ELit (LString ".."))))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "hi"))) (EApp (EVar "text") (ELit (LString "]"))))))))
(DFunDef false "printExprRaw" (PWild (PCon "ERangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "[|")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "closedBefore") (EVar "lo")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "lo")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EIf (EVar "incl") (ELit (LString "..=")) (ELit (LString ".."))))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "hi"))) (EApp (EVar "text") (ELit (LString "|]"))))))))
(DFunDef false "printExprRaw" (PWild (PCon "ESlice" (PVar "e") (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString ".[")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "closedBefore") (EVar "lo")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "lo")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EIf (EVar "incl") (ELit (LString "..=")) (ELit (LString ".."))))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "hi"))) (EApp (EVar "text") (ELit (LString "]")))))))))
(DFunDef false "printExprRaw" (PWild (PCon "EVarAt" (PVar "n") PWild)) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EMethodAt" (PVar "n") PWild PWild)) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "EDictAt" (PVar "n") PWild PWild)) (EApp (EVar "text") (EVar "n")))
(DFunDef false "printExprRaw" (PWild (PCon "ELoc" (PVar "l") (PVar "e"))) (EApp (EApp (EVar "printExprRaw") (EApp (EVar "Some") (EVar "l"))) (EVar "e")))
(DFunDef false "printExprRaw" ((PVar "loc") (PCon "EDoOrigin" PWild (PVar "e"))) (EApp (EApp (EVar "printExprRaw") (EVar "loc")) (EVar "e")))
(DTypeSig false "indexedDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "indexedDoc" ((PVar "e")) (EIf (EApp (EVar "endsWithBrace") (EVar "e")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e"))) (EApp (EVar "text") (ELit (LString ")"))))) (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "e"))))
(DTypeSig false "updateBaseDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "updateBaseDoc" ((PVar "e")) (EBlock (DoLet false false (PVar "prec") (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EAnnot" PWild PWild) () (EVar "precTop")) (arm PWild () (EIf (EApp (EVar "looserThanPipe") (EVar "e")) (EVar "precPipe") (EVar "precTop"))))) (DoLet false false (PVar "d") (EApp (EApp (EVar "closedBefore") (EVar "e")) (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EApp (EVar "printExpr") (EVar "prec")) (EVar "e")))))) (DoExpr (EIf (EApp (EVar "docHasHardline") (EVar "d")) (EVar "d") (EApp (EVar "text") (EApp (EVar "renderFlat") (EVar "d")))))))
(DTypeSig false "updatePieces" (TyFun (TyCon "Doc") (TyFun (TyApp (TyCon "Option") (TyCon "Loc")) (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "FieldAssign")) (TyCon "Doc"))))))
(DFunDef false "updatePieces" ((PVar "headD") (PVar "loc") (PVar "base") (PVar "fs")) (EApp (EApp (EApp (EVar "bracedAfter") (EVar "headD")) (EApp (EVar "literalForced") (EVar "loc"))) (EApp (EApp (EMethodRef "map") (EVar "fieldAssignPiece")) (EApp (EApp (EVar "dottedAssigns") (EVar "base")) (EVar "fs")))))
(DTypeSig false "fieldAssignPiece" (TyFun (TyCon "FieldAssign") (TyCon "Piece")))
(DFunDef false "fieldAssignPiece" ((PCon "FieldAssign" (PVar "k") (PVar "v"))) (EMatch (EApp (EVar "exprSpan") (EVar "v")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 4))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "k"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "v"))))))))))
(DTypeSig false "setElemPiece" (TyFun (TyCon "Expr") (TyCon "Piece")))
(DFunDef false "setElemPiece" ((PVar "e")) (EMatch (EApp (EVar "exprSpan") (EVar "e")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EBlock (DoLet false false (PVar "prec") (EIf (EApp (EVar "looserThanPipe") (EVar "e")) (EVar "precPipe") (EVar "precTop"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "printExpr") (EVar "prec")) (EVar "e")))))))))
(DTypeSig false "mapKvPiece" (TyFun (TyTuple (TyCon "Expr") (TyCon "Expr")) (TyCon "Piece")))
(DFunDef false "mapKvPiece" ((PTuple (PVar "k") (PVar "v"))) (EMatch (EApp (EVar "kvSpan") (ETuple (EVar "k") (EVar "v"))) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "mapKvDoc") (EVar "k")) (EVar "v")))))))
(DTypeSig false "mapKvDoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "mapKvDoc" ((PVar "k") (PVar "v")) (EBlock (DoLet false false (PVar "kD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EApp (EVar "printExpr") (EVar "precPipe")) (EVar "k"))))) (DoExpr (EApp (EApp (EVar "Cat") (EVar "kD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " => ")))) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "v")))))))
(DTypeSig false "interpPartDoc" (TyFun (TyCon "InterpPart") (TyCon "Doc")))
(DFunDef false "interpPartDoc" ((PCon "InterpStr" (PVar "s"))) (EApp (EVar "text") (EApp (EVar "stringEscaped") (EVar "s"))))
(DFunDef false "interpPartDoc" ((PCon "InterpExpr" (PVar "e"))) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "inHoleRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inHoleRef")) (EVar "True"))) (DoLet false false (PVar "printed") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e"))) (DoLet false false (PVar "d") (EIf (EVar "saved") (EVar "printed") (EApp (EVar "flatDoc") (EVar "printed")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "inHoleRef")) (EVar "saved"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "\\{")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString "}"))))))))
(DTypeSig false "stringEscaped" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "stringEscaped" ((PVar "s")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "escSChars") (EVar "hiddenInSource")) (EApp (EVar "stringToChars") (EVar "s")))))
(DTypeSig false "sepBody" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "sepBody" ((PVar "sep") (PVar "body")) (EApp (EApp (EApp (EVar "sepBodyAt") (EVar "False")) (EVar "sep")) (EVar "body")))
(DTypeSig false "sepBodyAt" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "sepBodyAt" ((PVar "sameLine") (PVar "sep") (PVar "body")) (EApp (EApp (EVar "bracketed") (EVar "False")) (ELam (PWild) (EApp (EApp (EApp (EVar "sepBodyDoc") (EVar "sameLine")) (EVar "sep")) (EVar "body")))))
(DTypeSig false "sepBodyDoc" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "sepBodyDoc" ((PVar "sameLine") (PVar "sep") (PVar "body")) (EIf (EApp (EVar "isGuardsBody") (EVar "body")) (EApp (EVar "printExprBody") (EVar "body")) (EIf (EApp (EVar "isBareBlock") (EVar "body")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EVar "printExprBody") (EVar "body"))) (EIf (EBinOp "&&" (EApp (EVar "isKeywordBlock") (EVar "body")) (EApp (EVar "not") (EApp (EVar "commentAbove") (EVar "body")))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "printExprBody") (EVar "body"))) (DoExpr (EIf (EVar "sameLine") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EBinOp "++" (EVar "sep") (ELit (LString " "))))) (EVar "b")) (EApp (EApp (EVar "Alt") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EBinOp "++" (EVar "sep") (ELit (LString " "))))) (EVar "b"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EVar "b")))))))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "s") (EFieldAccess (EApp (EVar "exprSpan") (EVar "body")) "startLine")) (DoLet false false (PVar "leading") (EIf (EBinOp ">" (EVar "s") (ELit (LInt 0))) (EApp (EVar "popBefore") (EVar "s")) (EListLit))) (DoExpr (EIf (EApp (EVar "isNonEmptyL") (EVar "leading")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "leadingCommentsDoc") (EVar "leading")) (EVar "s"))) (EApp (EApp (EVar "soloDoc") (EVar "body")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "body")))))))) (EIf (EBinOp "||" (EApp (EVar "isDelimitedBody") (EVar "body")) (EApp (EVar "appHugsLast") (EVar "body"))) (EApp (EApp (EVar "Hang") (EVar "sep")) (EApp (EApp (EVar "soloDoc") (EVar "body")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "body"))))) (EIf (EVar "sameLine") (EBlock (DoLet false false (PVar "solo") (EApp (EApp (EVar "soloDoc") (EVar "body")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "body"))))) (DoLet false false (PVar "flat") (EApp (EVar "flatDoc") (EVar "solo"))) (DoExpr (EIf (EApp (EVar "docHasHardline") (EDictApp "flat")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EVar "group") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EVar "solo"))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EBinOp "++" (EVar "sep") (ELit (LString " "))))) (EDictApp "flat"))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "sep"))) (EApp (EVar "group") (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "soloDoc") (EVar "body")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "body"))))))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "commentAbove" (TyFun (TyCon "Expr") (TyCon "Bool")))
(DFunDef false "commentAbove" ((PVar "e")) (EBlock (DoLet false false (PVar "s") (EFieldAccess (EApp (EVar "exprSpan") (EVar "e")) "startLine")) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EUnOp "!" (EVar "noClaimRef"))) (EBinOp ">" (EVar "s") (ELit (LInt 0)))) (EApp (EApp (EVar "pendingWithin") (ELit (LInt 0))) (EBinOp "-" (EVar "s") (ELit (LInt 1))))))))
(DTypeSig false "printExprBody" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "printExprBody" ((PVar "e")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e")))
(DTypeSig false "stmtPiece" (TyFun (TyCon "DoStmt") (TyCon "Piece")))
(DFunDef false "stmtPiece" ((PVar "st")) (EMatch (EApp (EVar "stmtSpan") (EVar "st")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 1))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "printDoStmt") (EVar "st")))))))))
(DTypeSig false "printBlock" (TyFun (TyApp (TyCon "List") (TyCon "DoStmt")) (TyCon "Doc")))
(DFunDef false "printBlock" ((PVar "stmts")) (EApp (EVar "printBlockPieces") (EApp (EApp (EMethodRef "map") (EVar "stmtPiece")) (EVar "stmts"))))
(DTypeSig false "printBlockPieces" (TyFun (TyApp (TyCon "List") (TyCon "Piece")) (TyCon "Doc")))
(DFunDef false "printBlockPieces" ((PVar "pieces")) (EApp (EVar "indentBlock") (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EVar "pieces")))))
(DTypeSig false "letBlockPieces" (TyFun (TyCon "Expr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Piece")))))
(DFunDef false "letBlockPieces" ((PCon "ELoc" PWild (PVar "e"))) (EApp (EVar "letBlockPieces") (EVar "e")))
(DFunDef false "letBlockPieces" ((PCon "EBlock" (PVar "stmts"))) (EApp (EVar "Some") (EApp (EApp (EMethodRef "map") (EVar "stmtPiece")) (EVar "stmts"))))
(DFunDef false "letBlockPieces" ((PCon "ELet" (PVar "site") (PVar "isf") (PVar "pat") (PVar "rhs") (PVar "body"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EVar "stmtPiece") (EApp (EApp (EApp (EApp (EApp (EVar "DoLet") (EVar "False")) (EVar "isf")) (EVar "pat")) (EVar "rhs")) (EVar "site"))) (EVar "$sec$s")))) (EApp (EVar "letBlockPieces") (EVar "body"))))
(DFunDef false "letBlockPieces" ((PCon "ELetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "letRecPieces") (EVar "binds"))) (ELam ((PVar "heads")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "letBlockPieces") (EVar "body"))) (ELam ((PVar "rest")) (EApp (EMethodRef "pure") (EBinOp "++" (EVar "heads") (EVar "rest"))))))))
(DFunDef false "letBlockPieces" (PWild) (EVar "None"))
(DTypeSig false "letRecPieces" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "Piece")))))
(DFunDef false "letRecPieces" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "letRecPieces" ((PCons (PCon "LetBind" (PVar "name") (PList (PCon "FunClause" (PVar "pats") (PVar "rhs"))) PWild PWild) (PVar "rest"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EApp (EApp (EApp (EVar "letRecPiece") (EVar "name")) (EVar "pats")) (EVar "rhs")) (EVar "$sec$s")))) (EApp (EVar "letRecPieces") (EVar "rest"))))
(DFunDef false "letRecPieces" (PWild) (EVar "None"))
(DTypeSig false "letRecPiece" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Piece")))))
(DFunDef false "letRecPiece" ((PVar "name") (PVar "pats") (PVar "rhs")) (EMatch (EApp (EVar "exprSpan") (EVar "rhs")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "groupLetKeyword") (EVar "pats")) (EVar "rhs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "pats")))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "rhs"))))))))))
(DTypeSig false "groupLetKeyword" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "groupLetKeyword" ((PVar "pats") (PVar "rhs")) (EMatch (ETuple (EVar "pats") (EApp (EVar "unwrapLams") (EVar "rhs"))) (arm (PTuple (PList) (PTuple (PList) PWild)) () (EApp (EVar "text") (ELit (LString "let ")))) (arm PWild () (EApp (EVar "text") (ELit (LString "let rec "))))))
(DTypeSig false "printDoStmt" (TyFun (TyCon "DoStmt") (TyCon "Doc")))
(DFunDef false "printDoStmt" ((PCon "DoBind" (PVar "pat") (PVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatNoBareOr") (EVar "pat"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " <- ")))) (EApp (EVar "printExprBody") (EVar "e")))))
(DFunDef false "printDoStmt" ((PCon "DoExpr" (PVar "e"))) (EApp (EVar "printExprBody") (EVar "e")))
(DFunDef false "printDoStmt" ((PCon "DoLet" (PVar "isMut") (PCon "False") (PVar "pat") (PVar "e") PWild)) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EApp (EVar "Cat") (EIf (EVar "isMut") (EApp (EVar "text") (ELit (LString "mut "))) (EVar "Nil"))) (EApp (EApp (EVar "letBindingDoc") (EVar "pat")) (EVar "e")))))
(DFunDef false "printDoStmt" ((PCon "DoLet" (PVar "isMut") (PCon "True") (PVar "pat") (PVar "e") PWild)) (EApp (EApp (EApp (EVar "printDoLetRec") (EVar "isMut")) (EVar "pat")) (EVar "e")))
(DFunDef false "printDoStmt" ((PCon "DoAssign" (PVar "x") (PVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "x"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "e"))))
(DTypeSig false "printLetBinderPat" (TyFun (TyCon "Pat") (TyCon "Doc")))
(DFunDef false "printLetBinderPat" ((PVar "pat")) (EIf (EApp (EVar "letBinderNeedsParens") (EVar "pat")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPat") (EVar "pat"))) (EApp (EVar "text") (ELit (LString ")"))))) (EApp (EVar "printPat") (EVar "pat"))))
(DTypeSig false "printDoLetRec" (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "printDoLetRec" ((PVar "isMut") (PCon "PVar" (PVar "f") PWild PWild) (PVar "rhs")) (EMatch (EApp (EVar "unwrapLams") (EVar "rhs")) (arm (PTuple (PList) (PVar "body")) () (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let rec ")))) (EApp (EApp (EVar "Cat") (EIf (EVar "isMut") (EApp (EVar "text") (ELit (LString "mut "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "f"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "body")))))) (arm (PTuple (PVar "args") (PVar "body")) () (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EApp (EVar "Cat") (EIf (EVar "isMut") (EApp (EVar "text") (ELit (LString "mut "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "f"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "args"))))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "body"))))))))
(DFunDef false "printDoLetRec" ((PVar "isMut") (PVar "pat") (PVar "rhs")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let rec ")))) (EApp (EApp (EVar "Cat") (EIf (EVar "isMut") (EApp (EVar "text") (ELit (LString "mut "))) (EVar "Nil"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printLetBinderPat") (EVar "pat"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "rhs"))))))
(DTypeSig false "printELet" (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc"))))))
(DFunDef false "printELet" ((PCon "True") (PCon "PVar" (PVar "f") PWild PWild) (PVar "rhs") (PVar "e2")) (EMatch (EApp (EVar "unwrapLams") (EVar "rhs")) (arm (PTuple (PList) PWild) () (EApp (EApp (EApp (EVar "letInDoc") (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString "let rec ")) (EApp (EVar "$core.display") (EVar "f"))) (ELit (LString ""))))) (EVar "rhs")) (EVar "e2"))) (arm (PTuple (PVar "args") (PVar "body")) () (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "f"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "args")))))) (DoExpr (EApp (EApp (EApp (EVar "letInDoc") (EVar "headD")) (EVar "body")) (EVar "e2")))))))
(DFunDef false "printELet" (PWild (PVar "pat") (PVar "e1") (PVar "e2")) (EMatch (EApp (EApp (EVar "letAnnotRhs") (EVar "pat")) (EVar "e1")) (arm (PCon "Some" (PTuple (PVar "ty") (PVar "inner"))) () (EApp (EApp (EApp (EVar "letInDoc") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printLetBinderPat") (EVar "pat"))) (EApp (EVar "annotSuffixDoc") (EVar "ty"))))) (EVar "inner")) (EVar "e2"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "letInDoc") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "let ")))) (EApp (EVar "printLetBinderPat") (EVar "pat")))) (EVar "e1")) (EVar "e2")))))
(DTypeSig false "letBindingDoc" (TyFun (TyCon "Pat") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "letBindingDoc" ((PVar "pat") (PVar "e")) (EMatch (EApp (EApp (EVar "letAnnotRhs") (EVar "pat")) (EVar "e")) (arm (PCon "Some" (PTuple (PVar "ty") (PVar "inner"))) () (EApp (EApp (EVar "Cat") (EApp (EVar "printLetBinderPat") (EVar "pat"))) (EApp (EApp (EVar "Cat") (EApp (EVar "annotSuffixDoc") (EVar "ty"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "inner"))))) (arm (PCon "None") () (EApp (EApp (EVar "Cat") (EApp (EVar "printLetBinderPat") (EVar "pat"))) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "e"))))))
(DTypeSig false "annotSuffixDoc" (TyFun (TyCon "Ty") (TyCon "Doc")))
(DFunDef false "annotSuffixDoc" ((PVar "ty")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " : ")))) (EApp (EVar "printType") (EVar "ty"))))
(DTypeSig false "letInDoc" (TyFun (TyCon "Doc") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "letInDoc" ((PVar "headD") (PVar "rhs") (PVar "e2")) (EBlock (DoLet false false (PVar "rhsD") (EApp (EApp (EVar "closedBefore") (EVar "rhs")) (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "printExprBody") (EVar "rhs")))))) (DoLet false false (PVar "bodyD") (EApp (EApp (EVar "soloDoc") (EVar "e2")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "e2"))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EVar "rhsD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " in")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EVar "bodyD")))))))))))
(DTypeSig false "closedBefore" (TyFun (TyCon "Expr") (TyFun (TyCon "Doc") (TyCon "Doc"))))
(DFunDef false "closedBefore" ((PVar "e") (PVar "d")) (EIf (EBinOp "&&" (EApp (EVar "docHasHardline") (EVar "d")) (EApp (EVar "endsInLayoutBlock") (EVar "e"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")"))))) (EIf (EApp (EVar "endsIndentedWhenBroken") (EVar "e")) (EApp (EVar "bracketedWhenBroken") (EVar "d")) (EIf (EVar "otherwise") (EVar "d") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "letRecInDoc" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "letRecInDoc" ((PVar "binds") (PVar "body")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "printExprBody") (EVar "body"))) (clause ((PCons (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBlock (DoLet false false (PVar "inner") (EApp (EVar "go") (EVar "rest"))) (DoExpr (EMatch (EVar "clauses") (arm (PList (PCon "FunClause" (PVar "pats") (PVar "rhs"))) () (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "groupLetKeyword") (EVar "pats")) (EVar "rhs"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "name"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "pats")))))) (DoLet false false (PVar "rhsD") (EApp (EApp (EVar "closedBefore") (EVar "rhs")) (EApp (EApp (EVar "withBound") (EFieldAccess (EApp (EVar "exprSpan") (EVar "body")) "startLine")) (ELam (PWild) (EApp (EVar "printExprBody") (EVar "rhs")))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EVar "rhsD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " in")))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EVar "inner"))))))))))) (arm PWild () (EVar "inner")))))))) (EApp (EVar "go") (EVar "binds"))))
(DTypeSig false "printIf" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "printIf" ((PVar "c") (PVar "t") (PVar "els")) (EApp (EVar "group") (EApp (EApp (EApp (EVar "ifLadder") (EVar "c")) (EVar "t")) (EVar "els"))))
(DTypeSig false "ifLadder" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "ifLadder" ((PVar "c") (PVar "t") (PVar "els")) (EBlock (DoLet false false (PVar "condD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "condExprDoc") (EVar "c"))))) (DoLet false false (PVar "mkBranch") (ELam (PWild) (EApp (EApp (EApp (EVar "ifBranchOf") (ELit (LString "then"))) (EVar "t")) (EIf (EApp (EVar "isUnitLit") (EVar "els")) (EVar "printExprBody") (EVar "beforeElseDoc"))))) (DoLet false false (PVar "thenD") (EApp (EApp (EVar "withBound") (EFieldAccess (EApp (EVar "exprSpan") (EVar "els")) "startLine")) (EVar "mkBranch"))) (DoLet false false (PVar "elseD") (EApp (EVar "ifElsePart") (EVar "els"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "if ")))) (EApp (EApp (EVar "Cat") (EVar "condD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "Cat") (EVar "thenD")) (EVar "elseD"))))))))
(DTypeSig false "ifLetDoc" (TyFun (TyTuple (TyCon "Pat") (TyCon "Expr") (TyCon "Expr") (TyCon "Expr")) (TyCon "Doc")))
(DFunDef false "ifLetDoc" ((PTuple (PVar "p") (PVar "sc") (PVar "t") (PVar "els"))) (EBlock (DoLet false false (PVar "scD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "condExprDoc") (EVar "sc"))))) (DoLet false false (PVar "mkBranch") (ELam (PWild) (EApp (EApp (EApp (EVar "ifBranchOf") (ELit (LString "then"))) (EVar "t")) (EIf (EApp (EVar "danglesElse") (EVar "t")) (EVar "parenDoc") (EVar "printExprBody"))))) (DoLet false false (PVar "thenD") (EApp (EApp (EVar "withBound") (EFieldAccess (EApp (EVar "exprSpan") (EVar "els")) "startLine")) (EVar "mkBranch"))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "if let ")))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatListElem") (EVar "p"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " = ")))) (EApp (EApp (EVar "Cat") (EVar "scD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "Cat") (EVar "thenD")) (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "ifBranch") (ELit (LString "else"))) (EVar "els"))))))))))))
(DTypeSig false "ifElsePart" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "ifElsePart" ((PVar "els")) (EIf (EApp (EVar "isUnitLit") (EVar "els")) (EVar "Nil") (EIf (EVar "otherwise") (EMatch (EApp (EVar "stripLocE") (EVar "els")) (arm (PCon "EIf" (PVar "c2") (PVar "t2") (PVar "e2")) () (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "else ")))) (EApp (EApp (EApp (EVar "ifLadder") (EVar "c2")) (EVar "t2")) (EVar "e2"))))) (arm PWild () (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "ifBranch") (ELit (LString "else"))) (EVar "els"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "ifBranch" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "ifBranch" ((PVar "kw") (PVar "b")) (EApp (EApp (EApp (EVar "ifBranchOf") (EVar "kw")) (EVar "b")) (EVar "printExprBody")))
(DTypeSig false "ifBranchOf" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyFun (TyCon "Expr") (TyCon "Doc")) (TyCon "Doc")))))
(DFunDef false "ifBranchOf" ((PVar "kw") (PVar "b") (PVar "print")) (EApp (EApp (EVar "bracketed") (EVar "False")) (ELam (PWild) (EApp (EApp (EApp (EVar "ifBranchDoc") (EVar "kw")) (EVar "b")) (EDictApp "print")))))
(DTypeSig false "ifBranchDoc" (TyFun (TyCon "String") (TyFun (TyCon "Expr") (TyFun (TyFun (TyCon "Expr") (TyCon "Doc")) (TyCon "Doc")))))
(DFunDef false "ifBranchDoc" ((PVar "kw") (PVar "b") (PVar "print")) (EIf (EApp (EVar "isBareBlock") (EVar "b")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "kw"))) (EApp (EVar "printExprBody") (EVar "b"))) (EIf (EBinOp "&&" (EApp (EVar "isKeywordBlock") (EVar "b")) (EApp (EVar "not") (EApp (EVar "commentAbove") (EVar "b")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "kw"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printExprBody") (EVar "b")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "kw"))) (EApp (EVar "nest") (EApp (EApp (EVar "Cat") (EVar "Line")) (EApp (EApp (EVar "soloDoc") (EVar "b")) (ELam (PWild) (EApp (EDictApp "print") (EVar "b"))))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "beforeElseDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "beforeElseDoc" ((PVar "b")) (EBlock (DoLet false false (PVar "d") (EApp (EVar "printExprBody") (EVar "b"))) (DoExpr (EIf (EApp (EVar "danglesElse") (EVar "b")) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "FlatAlt") (EVar "Nil")) (EApp (EVar "text") (ELit (LString "("))))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EApp (EVar "FlatAlt") (EVar "Nil")) (EApp (EVar "text") (ELit (LString ")")))))) (EVar "d")))))
(DTypeSig false "printMatch" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Doc"))))
(DFunDef false "printMatch" ((PVar "sc") (PVar "arms")) (EBlock (DoLet false false (PCon "Span" (PVar "s") PWild (PVar "en") PWild) (EApp (EVar "exprSpan") (EVar "sc"))) (DoLet false false (PVar "mk") (ELam (PWild) (EApp (EVar "matchScrutineeDoc") (EVar "sc")))) (DoLet false false (PVar "scD") (EIf (EApp (EVar "isDelimitedBody") (EVar "sc")) (EApp (EApp (EVar "withinBrackets") (EVar "en")) (EVar "mk")) (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EApp (EVar "withBound") (EVar "s")) (EVar "mk")))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "match ")))) (EApp (EApp (EVar "Cat") (EVar "scD")) (EApp (EVar "printMatchArms") (EVar "arms")))))))
(DTypeSig false "matchScrutineeDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "matchScrutineeDoc" ((PVar "sc")) (EBlock (DoLet false false (PVar "d") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "sc"))) (DoLet false false (PVar "wrapped") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")")))))) (DoExpr (EIf (EBinOp ">=" (EApp (EVar "exprPrec") (EVar "sc")) (EVar "precAtom")) (EVar "d") (EIf (EApp (EVar "docHasHardline") (EVar "d")) (EIf (EApp (EVar "appHugsLast") (EVar "sc")) (EApp (EApp (EVar "Alt") (EVar "d")) (EVar "wrapped")) (EIf (EApp (EVar "isDelimitedBody") (EVar "sc")) (EVar "d") (EVar "wrapped"))) (EBlock (DoLet false false (PVar "flat") (EApp (EVar "renderFlat") (EVar "d"))) (DoExpr (EIf (EApp (EVar "hugsPerLineLiteral") (EVar "sc")) (EApp (EApp (EApp (EVar "AltBelow") (EBinOp "+" (EApp (EVar "stringLength") (ELit (LString "match "))) (EApp (EVar "stringLength") (EDictApp "flat")))) (EApp (EVar "text") (EDictApp "flat"))) (EApp (EApp (EVar "Alt") (EVar "d")) (EVar "wrapped"))) (EApp (EApp (EVar "Alt") (EApp (EVar "text") (EDictApp "flat"))) (EVar "wrapped"))))))))))
(DTypeSig false "armPiece" (TyFun (TyCon "Arm") (TyCon "Piece")))
(DFunDef false "armPiece" ((PVar "arm")) (EMatch (EApp (EVar "armSpan") (EVar "arm")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 0))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "matchArmDoc") (EVar "arm")))))))))
(DTypeSig false "printMatchArms" (TyFun (TyApp (TyCon "List") (TyCon "Arm")) (TyCon "Doc")))
(DFunDef false "printMatchArms" ((PVar "arms")) (EApp (EVar "indentBlock") (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EApp (EApp (EMethodRef "map") (EVar "armPiece")) (EVar "arms"))))))
(DTypeSig false "matchArmDoc" (TyFun (TyCon "Arm") (TyCon "Doc")))
(DFunDef false "matchArmDoc" ((PCon "Arm" (PVar "pat") (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PVar "guardsD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "matchGuardsDoc") (EVar "guards"))))) (DoExpr (EApp (EApp (EVar "Cat") (EApp (EVar "printPatArm") (EVar "pat"))) (EApp (EApp (EVar "Cat") (EVar "guardsD")) (EApp (EVar "armBodyDoc") (EVar "body")))))))
(DTypeSig false "armBodyDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "armBodyDoc" ((PVar "body")) (EMatch (EApp (EVar "stripLocE") (EVar "body")) (arm (PCon "ELetGroup" (PVar "binds") (PVar "inner")) () (EApp (EApp (EVar "whereArmDoc") (EVar "binds")) (EVar "inner"))) (arm PWild () (EApp (EApp (EVar "sepBody") (ELit (LString " =>"))) (EVar "body")))))
(DTypeSig false "whereArmDoc" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "whereArmDoc" ((PVar "binds") (PVar "inner")) (EBlock (DoLet false false (PVar "bodyD") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EVar "printExprBody") (EVar "inner"))))) (DoExpr (EMatch (EApp (EVar "exprSpan") (EVar "inner")) (arm (PCon "Span" PWild PWild (PVar "en") (PVar "ec")) () (EBlock (DoLet false false (PVar "trailDoc") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EVar "LineComment") (EApp (EVar "pcText") (EVar "c"))))) (EApp (EApp (EVar "popTrailingAt") (EVar "en")) (EVar "ec"))))) (DoLet false false (PVar "headD") (EIf (EApp (EVar "not") (EApp (EVar "docHasHardline") (EVar "bodyD"))) (EApp (EVar "text") (EBinOp "++" (ELit (LString " => ")) (EApp (EVar "renderFlat") (EVar "bodyD")))) (EIf (EApp (EVar "endsInLayoutBlock") (EVar "inner")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " => (")))) (EApp (EApp (EVar "Cat") (EVar "bodyD")) (EApp (EVar "text") (ELit (LString ")"))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " => ")))) (EVar "bodyD"))))) (DoExpr (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " where")))) (EApp (EApp (EVar "Cat") (EVar "trailDoc")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EVar "letGroupClauses") (EVar "binds")))))))))))))
(DTypeSig false "matchGuardsDoc" (TyFun (TyApp (TyCon "List") (TyCon "Guard")) (TyCon "Doc")))
(DFunDef false "matchGuardsDoc" ((PList)) (EVar "Nil"))
(DFunDef false "matchGuardsDoc" ((PVar "guards")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " if ")))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "guardDoc")) (EVar "guards")))))
(DTypeSig false "guardDoc" (TyFun (TyCon "Guard") (TyCon "Doc")))
(DFunDef false "guardDoc" ((PCon "GBool" (PVar "g"))) (EApp (EApp (EVar "printExpr") (EVar "precPipe")) (EVar "g")))
(DFunDef false "guardDoc" ((PCon "GBind" (PVar "gp") (PVar "g"))) (EApp (EApp (EVar "Cat") (EApp (EVar "printPatNoBareOr") (EVar "gp"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " <- ")))) (EApp (EApp (EVar "printExpr") (EVar "precPipe")) (EVar "g")))))
(DTypeSig false "condExprDoc" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "condExprDoc" ((PVar "c")) (EMatch (EApp (EVar "stripLocE") (EVar "c")) (arm (PCon "EMatch" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "EIf" PWild PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "ELet" PWild PWild PWild PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "ELetGroup" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "EAnnot" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "EDo" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm (PCon "ELam" PWild PWild) () (EApp (EVar "parenDoc") (EVar "c"))) (arm PWild () (EApp (EApp (EVar "closedBefore") (EVar "c")) (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "c"))))))
(DTypeSig false "guardArmPiece" (TyFun (TyCon "GuardArm") (TyCon "Piece")))
(DFunDef false "guardArmPiece" ((PVar "arm")) (EMatch (EApp (EVar "guardArmSpan") (EVar "arm")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EVar "guardArmDoc") (EVar "arm")))))))
(DTypeSig false "printGuardArms" (TyFun (TyApp (TyCon "List") (TyCon "GuardArm")) (TyCon "Doc")))
(DFunDef false "printGuardArms" ((PVar "arms")) (EApp (EVar "indentBlock") (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EApp (EApp (EMethodRef "map") (EVar "guardArmPiece")) (EVar "arms"))))))
(DTypeSig false "guardArmDoc" (TyFun (TyCon "GuardArm") (TyCon "Doc")))
(DFunDef false "guardArmDoc" ((PCon "GuardArm" (PVar "guards") (PVar "body"))) (EBlock (DoLet false false (PVar "hd") (EApp (EVar "noClaimDoc") (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "| ")))) (EApp (EApp (EVar "sepBy") (EApp (EVar "text") (ELit (LString ", ")))) (EApp (EApp (EMethodRef "map") (EVar "guardDoc")) (EVar "guards"))))))) (DoExpr (EApp (EApp (EVar "Cat") (EVar "hd")) (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "body"))))))
(DTypeSig false "printBinOp" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "printBinOp" ((PVar "e")) (EBlock (DoLet false false (PVar "op") (EApp (EVar "topOp") (EVar "e"))) (DoLet false false (PVar "prec") (EApp (EVar "binopPrec") (EVar "op"))) (DoExpr (EIf (EBinOp "==" (EVar "op") (ELit (LString ":="))) (EMatch (EApp (EVar "stripLocE") (EVar "e")) (arm (PCon "EBinOp" PWild (PVar "l") (PVar "r") PWild) () (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EBinOp "+" (EVar "precAssign") (ELit (LInt 1)))) (EVar "l"))) (EApp (EApp (EVar "sepBody") (ELit (LString " :="))) (EVar "r")))) (arm PWild () (EVar "Nil"))) (EBlock (DoLet false false (PVar "ra") (EApp (EVar "isRightAssoc") (EVar "op"))) (DoLet false false (PVar "headPrec") (EIf (EVar "ra") (EBinOp "+" (EVar "prec") (ELit (LInt 1))) (EVar "prec"))) (DoLet false false (PVar "rightPrec") (EBinOp "+" (EVar "prec") (ELit (LInt 1)))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "collectChain") (EVar "prec")) (EListLit)) (EVar "e")) (arm (PTuple (PVar "head") (PVar "rights")) () (EBlock (DoLet false false (PVar "headPiece") (EMatch (EApp (EVar "exprSpan") (EVar "head")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "printOperand") (EVar "headPrec")) (EVar "head"))))))) (DoLet false false (PVar "ps") (EBinOp "::" (EVar "headPiece") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EApp (EVar "rightPiece") (EVar "rightPrec")) (EVar "r")))) (EVar "rights")))) (DoLet false false (PVar "outs") (EApp (EApp (EVar "pieceDocs") (EVar "noSep")) (EVar "ps"))) (DoExpr (EApp (EVar "group") (EApp (EVar "nest") (EApp (EVar "joinLine") (EVar "outs"))))))))))))))
(DTypeSig false "rightPiece" (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "String") (TyCon "Expr")) (TyCon "Piece"))))
(DFunDef false "rightPiece" ((PVar "rightPrec") (PTuple (PVar "o") (PVar "r"))) (EMatch (EApp (EVar "exprSpan") (EVar "r")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "o"))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EApp (EVar "printOperand") (EVar "rightPrec")) (EVar "r")))))))))
(DTypeSig false "printOperand" (TyFun (TyCon "Int") (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "printOperand" ((PVar "prec") (PVar "e")) (EApp (EApp (EVar "printExpr") (EVar "prec")) (EVar "e")))
(DTypeSig false "printAppSpine" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "printAppSpine" ((PVar "e")) (EMatch (EApp (EApp (EVar "collectApp") (EListLit)) (EVar "e")) (arm (PTuple (PVar "head") (PList)) () (EApp (EApp (EVar "printExpr") (EVar "precApp")) (EVar "head"))) (arm (PTuple (PVar "head") (PVar "args")) () (EBlock (DoLet false false (PVar "headD") (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "head"))) (DoLet false false (PVar "ps") (EApp (EApp (EVar "argPiecesIndexed") (EVar "head")) (EVar "args"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "appHugsLast") (EVar "e")) (EApp (EVar "not") (EApp (EVar "anyCommented") (EVar "ps")))) (EBlock (DoLet false false (PVar "initOuts") (EApp (EApp (EVar "pieceDocs") (EVar "noSep")) (EApp (EApp (EVar "argPiecesIndexed") (EVar "head")) (EApp (EVar "initList") (EVar "args"))))) (DoLet false false (PVar "initDocs") (EApp (EApp (EMethodRef "map") (EVar "pieceOutDoc")) (EVar "initOuts"))) (DoExpr (EMatch (EApp (EVar "last") (EVar "args")) (arm (PCon "Some" (PVar "lastArg")) () (EMatch (EApp (EApp (EApp (EVar "lastArgDocs") (EVar "head")) (EApp (EApp (EVar "argBefore") (EVar "head")) (EVar "args"))) (EVar "lastArg")) (arm (PTuple (PVar "openD") (PVar "closedD")) () (EBlock (DoLet false false (PVar "explode") (EApp (EVar "group") (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EApp (EVar "argLines") (EVar "head")) (EVar "args")) (EBinOp "++" (EVar "initDocs") (EListLit (EVar "closedD")))))))) (DoLet false false (PVar "hug") (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EVar "Cat") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "Whole") (EVar "d"))))) (EVar "initDocs")))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EVar "openD"))))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Alt") (EVar "hug")) (EVar "explode")))))))) (arm (PCon "None") () (EVar "headD"))))) (EBlock (DoLet false false (PVar "outs") (EApp (EApp (EVar "pieceDocs") (EVar "noSep")) (EVar "ps"))) (DoExpr (EApp (EVar "group") (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "headD")) (EApp (EApp (EApp (EVar "argLines") (EVar "head")) (EVar "args")) (EApp (EApp (EMethodRef "map") (EVar "pieceOutDoc")) (EVar "outs"))))))))))))))
(DTypeSig false "argLines" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyFun (TyApp (TyCon "List") (TyCon "Doc")) (TyCon "Doc")))))
(DFunDef false "argLines" ((PVar "head") (PVar "args") (PVar "docs")) (ELetGroup ((lgb "freeLines" (clause () (EUnOp "!" (EVar "bracketedRef")))) (lgb "tight" (clause ((PVar "arg")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "freeLines")) (EApp (EVar "isTightNegLitArg") (EVar "arg"))) (EApp (EVar "not") (EApp (EVar "headIsNumericHead") (EApp (EVar "stripLocE") (EVar "head"))))))) (lgb "argLine" (clause ((PVar "arg") (PVar "d")) (EApp (EApp (EVar "Cat") (EIf (EApp (EVar "tight") (EVar "arg")) (EApp (EVar "text") (ELit (LString " "))) (EVar "Line"))) (EVar "d"))))) (EApp (EVar "concatD") (EApp (EApp (EApp (EVar "zipWith") (EVar "argLine")) (EVar "args")) (EVar "docs")))))
(DTypeSig false "lastArgDocs" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyTuple (TyCon "Doc") (TyCon "Doc"))))))
(DFunDef false "lastArgDocs" ((PVar "head") (PVar "before") (PVar "arg")) (EMatch (EApp (EVar "stripLocE") (EVar "arg")) (arm (PCon "ELam" (PVar "pats") (PVar "body")) () (EBlock (DoLet false false (PVar "patsD") (EApp (EVar "lamParamsDoc") (EVar "pats"))) (DoLet false false (PVar "bodyPart") (EApp (EApp (EVar "sepBody") (ELit (LString " =>"))) (EVar "body"))) (DoLet false false (PVar "openD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "patsD")) (EApp (EApp (EVar "Cat") (EApp (EVar "openBody") (EVar "bodyPart"))) (EApp (EVar "text") (ELit (LString ")"))))))) (DoLet false false (PVar "closedD") (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "patsD")) (EApp (EApp (EVar "Cat") (EVar "bodyPart")) (EApp (EVar "text") (ELit (LString ")"))))))) (DoExpr (ETuple (EVar "openD") (EVar "closedD"))))) (arm PWild () (EBlock (DoLet false false (PVar "d") (EApp (EApp (EApp (EVar "appArgDoc") (EVar "head")) (EVar "before")) (EVar "arg"))) (DoExpr (ETuple (EApp (EVar "openDoc") (EVar "d")) (EVar "d")))))))
(DTypeSig false "openBody" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "openBody" ((PCon "Cat" (PVar "s") (PCon "Group" (PVar "g")))) (EApp (EApp (EVar "Cat") (EVar "s")) (EVar "g")))
(DFunDef false "openBody" ((PCon "Hang" (PVar "sep") (PVar "d"))) (EApp (EApp (EVar "hangInline") (EVar "sep")) (EVar "d")))
(DFunDef false "openBody" ((PVar "d")) (EVar "d"))
(DTypeSig false "openDoc" (TyFun (TyCon "Doc") (TyCon "Doc")))
(DFunDef false "openDoc" ((PCon "Group" (PVar "d"))) (EVar "d"))
(DFunDef false "openDoc" ((PCon "Cat" (PCon "Text" (PLit (LString "("))) (PCon "Cat" (PCon "Group" (PVar "d")) (PCon "Text" (PLit (LString ")")))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "openDoc" ((PCon "Cat" (PCon "Text" (PLit (LString "("))) (PCon "Cat" (PVar "d") (PCon "Text" (PLit (LString ")")))))) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EVar "d")) (EApp (EVar "text") (ELit (LString ")"))))))
(DFunDef false "openDoc" ((PVar "d")) (EVar "d"))
(DTypeSig false "argPieceAt" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Piece")))))
(DFunDef false "argPieceAt" ((PVar "head") (PVar "before") (PVar "arg")) (EMatch (EApp (EVar "exprSpan") (EVar "arg")) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s")) (EVar "sc")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EApp (EVar "appArgDoc") (EVar "head")) (EVar "before")) (EVar "arg")))))))
(DTypeSig false "argPiecesIndexed" (TyFun (TyCon "Expr") (TyFun (TyApp (TyCon "List") (TyCon "Expr")) (TyApp (TyCon "List") (TyCon "Piece")))))
(DFunDef false "argPiecesIndexed" ((PVar "head") (PVar "args")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "before") (PCons (PVar "a") (PVar "rest"))) (EBinOp "::" (EApp (EApp (EApp (EVar "argPieceAt") (EVar "head")) (EVar "before")) (EVar "a")) (EApp (EApp (EVar "go") (EVar "a")) (EVar "rest")))))) (EApp (EApp (EVar "go") (EVar "head")) (EVar "args"))))
(DTypeSig false "appArgDoc" (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyFun (TyCon "Expr") (TyCon "Doc")))))
(DFunDef false "appArgDoc" ((PVar "head") (PVar "before") (PVar "x")) (EIf (EApp (EApp (EVar "ctorArgNeedsParens") (EVar "before")) (EVar "x")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "(")))) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "x"))) (EApp (EVar "text") (ELit (LString ")"))))) (EIf (EBinOp "&&" (EApp (EVar "isTightNegLitArg") (EVar "x")) (EApp (EVar "not") (EApp (EVar "headIsNumericHead") (EApp (EVar "stripLocE") (EVar "head"))))) (EApp (EApp (EVar "printExprRaw") (EVar "None")) (EApp (EVar "stripLocE") (EVar "x"))) (EIf (EApp (EVar "isTightDerefArg") (EVar "x")) (EApp (EApp (EVar "printExprRaw") (EVar "None")) (EApp (EVar "stripLocE") (EVar "x"))) (EApp (EApp (EVar "printExpr") (EVar "precPostfix")) (EVar "x"))))))
(DTypeSig true "printDefRhs" (TyFun (TyCon "Expr") (TyCon "Doc")))
(DFunDef false "printDefRhs" ((PVar "body")) (EMatch (EApp (EVar "stripLocE") (EVar "body")) (arm (PCon "EGuards" (PVar "arms")) () (EApp (EVar "printGuardArms") (EVar "arms"))) (arm (PCon "ELetGroup" (PVar "binds") (PVar "inner")) () (EApp (EApp (EVar "printWhere") (EVar "binds")) (EVar "inner"))) (arm PWild () (EApp (EApp (EVar "sepBody") (ELit (LString " ="))) (EVar "body")))))
(DTypeSig false "printWhere" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Doc"))))
(DFunDef false "printWhere" ((PVar "binds") (PVar "inner")) (EBlock (DoLet false false (PVar "whereLine") (EApp (EApp (EVar "whereKeywordLine") (EVar "binds")) (EVar "inner"))) (DoLet false false (PVar "bodyD") (EApp (EApp (EVar "withBound") (EVar "whereLine")) (ELam (PWild) (EIf (EApp (EVar "isGuardsBody") (EVar "inner")) (EApp (EVar "printGuardArms") (EApp (EVar "guardArmsOf") (EVar "inner"))) (EApp (EApp (EApp (EVar "sepBodyAt") (EVar "True")) (ELit (LString " ="))) (EVar "inner")))))) (DoLet false false (PVar "above") (EIf (EBinOp ">" (EVar "whereLine") (ELit (LInt 0))) (EApp (EVar "popBefore") (EVar "whereLine")) (EListLit))) (DoLet false false (PVar "aboveD") (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "text") (EApp (EVar "pcText") (EVar "c")))))) (EVar "above")))) (DoExpr (EApp (EApp (EVar "Cat") (EVar "bodyD")) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EApp (EVar "Cat") (EVar "aboveD")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString "where")))) (EApp (EApp (EVar "Nest") (ELit (LInt 2))) (EApp (EVar "letGroupClauses") (EVar "binds")))))))))))
(DTypeSig false "whereKeywordLine" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyFun (TyCon "Expr") (TyCon "Int"))))
(DFunDef false "whereKeywordLine" ((PCons (PCon "LetBind" PWild (PCons (PVar "clause") PWild) PWild PWild) PWild) (PVar "inner")) (EMatch (ETuple (EApp (EVar "clauseSpan") (EVar "clause")) (EApp (EVar "exprSpan") (EVar "inner"))) (arm (PTuple (PCon "Span" (PVar "s") (PVar "sc") PWild PWild) (PCon "Span" PWild PWild (PVar "bodyEnd") PWild)) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 3))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "first") (PVar "firstCol")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 5))) (EVar "first")) (EVar "firstCol")) (arm (PTuple (PVar "line") (PVar "col")) () (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "first") (ELit (LInt 0))) (EBinOp "&&" (EBinOp "==" (EVar "line") (EVar "first")) (EBinOp "==" (EVar "col") (EVar "firstCol")))) (EBinOp "<" (EVar "line") (EVar "bodyEnd"))) (ELit (LInt 0)) (EVar "line")))))))))
(DFunDef false "whereKeywordLine" (PWild PWild) (ELit (LInt 0)))
(DTypeSig false "letGroupClauses" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyCon "Doc")))
(DFunDef false "letGroupClauses" ((PVar "bindings")) (EApp (EApp (EVar "Cat") (EVar "Hardline")) (EApp (EVar "joinHard") (EApp (EVar "pieceDocsHard") (EApp (EVar "clausePieces") (EVar "bindings"))))))
(DTypeSig false "clausePieces" (TyFun (TyApp (TyCon "List") (TyCon "LetBind")) (TyApp (TyCon "List") (TyCon "Piece"))))
(DFunDef false "clausePieces" ((PList)) (EListLit))
(DFunDef false "clausePieces" ((PCons (PCon "LetBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EApp (EApp (EVar "clausePiece") (EVar "name")) (EVar "c")))) (EVar "clauses")) (EApp (EVar "clausePieces") (EVar "rest"))))
(DTypeSig false "clausePiece" (TyFun (TyCon "String") (TyFun (TyCon "FunClause") (TyCon "Piece"))))
(DFunDef false "clausePiece" ((PVar "name") (PCon "FunClause" (PVar "pats") (PVar "rhs"))) (EMatch (EApp (EVar "clauseSpan") (EApp (EApp (EVar "FunClause") (EVar "pats")) (EVar "rhs"))) (arm (PCon "Span" (PVar "s") (PVar "sc") (PVar "en") (PVar "ec")) () (EMatch (EApp (EApp (EApp (EVar "unitStartAt") (ELit (LInt 3))) (EVar "s")) (EVar "sc")) (arm (PTuple (PVar "s2") (PVar "sc2")) () (EApp (EApp (EApp (EApp (EApp (EVar "Piece") (EVar "s2")) (EVar "sc2")) (EVar "en")) (EVar "ec")) (ELam (PWild) (EApp (EApp (EVar "Cat") (EApp (EApp (EVar "defHeader") (EVar "name")) (EVar "pats"))) (EApp (EVar "printDefRhs") (EVar "rhs"))))))))))
(DTypeSig true "defHeader" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "Doc"))))
(DFunDef false "defHeader" ((PVar "n") (PVar "pats")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (EVar "n"))) (EApp (EVar "concatD") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "Cat") (EApp (EVar "text") (ELit (LString " ")))) (EApp (EVar "printPatAtom") (EVar "p"))))) (EVar "pats")))))
