# META
source_lines=206
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/printer_comments.mdk — the comments a declaration is printed with: the ones
-- not yet placed, and how far a construct may claim one.

import support.util.{listLen}
import tools.printer_doc.{Doc}

-- `medaka fmt` sets the interior comments of the declaration being printed
-- (ascending by line) plus the line bound past which none of them belongs to
-- this declaration.  Every SEQUENCE the printer lays out — block statements,
-- match arms, guard arms, collection elements, record fields, application
-- arguments, chain operands, interface/impl methods — is printed as a list of
-- `Piece`s (source line span + doc builder), and `pieceDocs` attaches:
--   * every pending comment ABOVE a piece as its own line(s) before it;
--   * every pending non-standalone comment between a piece and the next as a
--     `LineComment` trailing that piece;
--   * standalone comments after the LAST piece as dangling lines;
--   * one blank line where the source had one or more.
-- A comment the walk never reaches stays pending; `medaka fmt` then falls back
-- to the declaration's source text so no comment is ever dropped.

-- line, column, lexeme, standalone (nothing but whitespace precedes it on its line)
public export data PComment = PComment Int Int String Bool

export
pcLine : PComment -> Int
pcLine (PComment l _ _ _) = l

export
pcText : PComment -> String
pcText (PComment _ _ t _) = t

pcCol : PComment -> Int
pcCol (PComment _ c _ _) = c

pcStandalone : PComment -> Bool
pcStandalone (PComment _ _ _ s) = s

-- last source line of a (possibly multi-line block) comment
export
pcEndLine : PComment -> Int
pcEndLine (PComment l _ t _) = l + countNewlines (stringToChars t) 0

countNewlines : Array Char -> Int -> Int
countNewlines cs i
  | i >= arrayLength cs = 0
  | arrayGetUnsafe i cs == '\n' = 1 + countNewlines cs (i + 1)
  | otherwise = countNewlines cs (i + 1)

commentsRef : Ref (List PComment)
commentsRef = Ref []

export
commentBoundRef : Ref Int
commentBoundRef = Ref 0

commentsUsedRef : Ref Int
commentsUsedRef = Ref 0

-- Install the pending comments for the next `printDecl` call.  `bound` is one
-- past the declaration's last source line.
export
setComments : List PComment -> Int -> Unit
setComments cs bound =
  commentsRef := cs
  commentBoundRef := bound
  declBoundRef := (bound, False)
  commentsUsedRef := 0

-- the declaration-level bound, or the closing line of the bracketed literal being
-- printed (`withinBrackets`): a sequence whose own bound is this one has nothing after
-- it there.  The flag is set while the next sequence printed is that literal's elements.
export
declBoundRef : Ref (Int, Bool)
declBoundRef = Ref (0, False)

-- The comments the last print did not place (and clear them).
export
takeLeftoverComments : Unit -> List PComment
takeLeftoverComments _ =
  let cs = !commentsRef
  commentsRef := []
  cs

-- How many comments the last print placed.
export
commentsPlaced : Unit -> Int
commentsPlaced _ = !commentsUsedRef

-- Pop every pending comment strictly above `line`.
export
popBefore : Int -> List PComment
popBefore line =
  let cs = !commentsRef
  match spanBefore line cs
    (mine, rest) =>
      commentsRef := rest
      commentsUsedRef := !commentsUsedRef + listLen mine
      mine

spanBefore : Int -> List PComment -> (List PComment, List PComment)
spanBefore _ [] = ([], [])
spanBefore line (c :: rest)
  | pcLine c < line = match spanBefore line rest
    (mine, left) => (c :: mine, left)
  | otherwise = ([], c :: rest)

-- Pop the pending NON-standalone comments on `line` at column `col` or later
-- (the trailing comments of a unit ending there).
export
popTrailingAt : Int -> Int -> List PComment
popTrailingAt line col =
  let cs = !commentsRef
  match partTrailing line col cs
    (mine, rest) =>
      commentsRef := rest
      commentsUsedRef := !commentsUsedRef + listLen mine
      mine

partTrailing : Int -> Int -> List PComment -> (List PComment, List PComment)
partTrailing line col xs0 = go xs0
  where
    go [] = ([], [])
    go (c :: rest)
      | pcLine c > line = ([], c :: rest)
      | pcLine c == line
        && not (pcStandalone c)
        && pcCol c >= col = match go rest
        (mine, left) => (c :: mine, left)
      | otherwise = match go rest
        (mine, left) => (mine, c :: left)

-- Pop the pending comments strictly above `line` that sit at column `col` or
-- deeper (the dangling comments of the sequence just printed).
export
popDanglingBefore : Int -> Int -> List PComment
popDanglingBefore line col =
  let cs = !commentsRef
  match partDangling line col cs
    (mine, rest) =>
      commentsRef := rest
      commentsUsedRef := !commentsUsedRef + listLen mine
      mine

partDangling : Int -> Int -> List PComment -> (List PComment, List PComment)
partDangling line col xs0 = go xs0
  where
    go [] = ([], [])
    go ((PComment cl cc t st) :: rest)
      | cl >= line = ([], PComment cl cc t st :: rest)
      | cc >= col = match go rest
        (mine, left) => (PComment cl cc t st :: mine, left)
      | otherwise = match go rest
        (mine, left) => (mine, PComment cl cc t st :: left)

-- Build a sub-document whose comments may not reach past line `b` (the start
-- line of whatever follows it): a condition before its `then` branch, a
-- let-in right-hand side before its body, a scrutinee before its arms.
export
withBound : Int -> (Unit -> Doc) -> Doc
withBound b mk =
  let saved = !commentBoundRef
  let narrowed = b > 0 && b < saved
  if narrowed then commentBoundRef := b
  let d = mk ()
  commentBoundRef := saved
  d

-- Build the sub-document of a literal whose closing bracket is on line `close`: its
-- comments are the ones above that line, those after its last element included.
export
withinBrackets : Int -> (Unit -> Doc) -> Doc
withinBrackets close mk =
  let saved = !declBoundRef
  if close > 0 then declBoundRef := (close, True)
  let d = withBound close mk
  declBoundRef := saved
  d

-- Build a sub-document inside which NO unit claims a comment: an `if`
-- condition, a guard, an unbracketed scrutinee, a let-in right-hand side, a map key.  A
-- comment inside one of those cannot be given its own line without splitting
-- the construct's keyword from its operand, so it stays pending and the
-- declaration falls back to its source text.
export
noClaimRef : Ref Bool
noClaimRef = Ref False

export
noClaimDoc : (Unit -> Doc) -> Doc
noClaimDoc mk =
  let saved = !noClaimRef
  noClaimRef := True
  let d = mk ()
  noClaimRef := saved
  d

-- Any pending comment whose line lies in [lo, hi]?
export
pendingWithin : Int -> Int -> Bool
pendingWithin lo hi = anyWithin lo hi !commentsRef

anyWithin : Int -> Int -> List PComment -> Bool
anyWithin lo hi xs0 = go xs0
  where
    go [] = False
    go (c :: rest) = pcLine c >= lo && pcLine c <= hi || go rest
# DESUGAR
(DUse false (UseGroup ("support" "util") ((mem "listLen" false))))
(DUse false (UseGroup ("tools" "printer_doc") ((mem "Doc" false))))
(DData Public "PComment" () ((variant "PComment" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "String") (TyCon "Bool")))) ())
(DTypeSig true "pcLine" (TyFun (TyCon "PComment") (TyCon "Int")))
(DFunDef false "pcLine" ((PCon "PComment" (PVar "l") PWild PWild PWild)) (EVar "l"))
(DTypeSig true "pcText" (TyFun (TyCon "PComment") (TyCon "String")))
(DFunDef false "pcText" ((PCon "PComment" PWild PWild (PVar "t") PWild)) (EVar "t"))
(DTypeSig false "pcCol" (TyFun (TyCon "PComment") (TyCon "Int")))
(DFunDef false "pcCol" ((PCon "PComment" PWild (PVar "c") PWild PWild)) (EVar "c"))
(DTypeSig false "pcStandalone" (TyFun (TyCon "PComment") (TyCon "Bool")))
(DFunDef false "pcStandalone" ((PCon "PComment" PWild PWild PWild (PVar "s"))) (EVar "s"))
(DTypeSig true "pcEndLine" (TyFun (TyCon "PComment") (TyCon "Int")))
(DFunDef false "pcEndLine" ((PCon "PComment" (PVar "l") PWild (PVar "t") PWild)) (EBinOp "+" (EVar "l") (EApp (EApp (EVar "countNewlines") (EApp (EVar "stringToChars") (EVar "t"))) (ELit (LInt 0)))))
(DTypeSig false "countNewlines" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "countNewlines" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0)) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\n"))) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "countNewlines") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "countNewlines") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "commentsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "PComment"))))
(DFunDef false "commentsRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "commentBoundRef" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "commentBoundRef" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig false "commentsUsedRef" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "commentsUsedRef" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig true "setComments" (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "setComments" ((PVar "cs") (PVar "bound")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EVar "cs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "bound"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "declBoundRef")) (ETuple (EVar "bound") (EVar "False")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsUsedRef")) (ELit (LInt 0))))))
(DTypeSig true "declBoundRef" (TyApp (TyCon "Ref") (TyTuple (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "declBoundRef" () (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (EVar "False"))))
(DTypeSig true "takeLeftoverComments" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "PComment"))))
(DFunDef false "takeLeftoverComments" (PWild) (EBlock (DoLet false false (PVar "cs") (EUnOp "!" (EVar "commentsRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EListLit))) (DoExpr (EVar "cs"))))
(DTypeSig true "commentsPlaced" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "commentsPlaced" (PWild) (EUnOp "!" (EVar "commentsUsedRef")))
(DTypeSig true "popBefore" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PComment"))))
(DFunDef false "popBefore" ((PVar "line")) (EBlock (DoLet false false (PVar "cs") (EUnOp "!" (EVar "commentsRef"))) (DoExpr (EMatch (EApp (EApp (EVar "spanBefore") (EVar "line")) (EVar "cs")) (arm (PTuple (PVar "mine") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsUsedRef")) (EBinOp "+" (EUnOp "!" (EVar "commentsUsedRef")) (EApp (EVar "listLen") (EVar "mine"))))) (DoExpr (EVar "mine"))))))))
(DTypeSig false "spanBefore" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyTuple (TyApp (TyCon "List") (TyCon "PComment")) (TyApp (TyCon "List") (TyCon "PComment"))))))
(DFunDef false "spanBefore" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "spanBefore" ((PVar "line") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "<" (EApp (EVar "pcLine") (EVar "c")) (EVar "line")) (EMatch (EApp (EApp (EVar "spanBefore") (EVar "line")) (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EBinOp "::" (EVar "c") (EVar "mine")) (EVar "left")))) (EIf (EVar "otherwise") (ETuple (EListLit) (EBinOp "::" (EVar "c") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "popTrailingAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PComment")))))
(DFunDef false "popTrailingAt" ((PVar "line") (PVar "col")) (EBlock (DoLet false false (PVar "cs") (EUnOp "!" (EVar "commentsRef"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "partTrailing") (EVar "line")) (EVar "col")) (EVar "cs")) (arm (PTuple (PVar "mine") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsUsedRef")) (EBinOp "+" (EUnOp "!" (EVar "commentsUsedRef")) (EApp (EVar "listLen") (EVar "mine"))))) (DoExpr (EVar "mine"))))))))
(DTypeSig false "partTrailing" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyTuple (TyApp (TyCon "List") (TyCon "PComment")) (TyApp (TyCon "List") (TyCon "PComment")))))))
(DFunDef false "partTrailing" ((PVar "line") (PVar "col") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EListLit) (EListLit))) (clause ((PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp ">" (EApp (EVar "pcLine") (EVar "c")) (EVar "line")) (ETuple (EListLit) (EBinOp "::" (EVar "c") (EVar "rest"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "pcLine") (EVar "c")) (EVar "line")) (EApp (EVar "not") (EApp (EVar "pcStandalone") (EVar "c")))) (EBinOp ">=" (EApp (EVar "pcCol") (EVar "c")) (EVar "col"))) (EMatch (EApp (EVar "go") (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EBinOp "::" (EVar "c") (EVar "mine")) (EVar "left")))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "go") (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EVar "mine") (EBinOp "::" (EVar "c") (EVar "left"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "popDanglingBefore" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PComment")))))
(DFunDef false "popDanglingBefore" ((PVar "line") (PVar "col")) (EBlock (DoLet false false (PVar "cs") (EUnOp "!" (EVar "commentsRef"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "partDangling") (EVar "line")) (EVar "col")) (EVar "cs")) (arm (PTuple (PVar "mine") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsUsedRef")) (EBinOp "+" (EUnOp "!" (EVar "commentsUsedRef")) (EApp (EVar "listLen") (EVar "mine"))))) (DoExpr (EVar "mine"))))))))
(DTypeSig false "partDangling" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyTuple (TyApp (TyCon "List") (TyCon "PComment")) (TyApp (TyCon "List") (TyCon "PComment")))))))
(DFunDef false "partDangling" ((PVar "line") (PVar "col") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EListLit) (EListLit))) (clause ((PCons (PCon "PComment" (PVar "cl") (PVar "cc") (PVar "t") (PVar "st")) (PVar "rest"))) (EIf (EBinOp ">=" (EVar "cl") (EVar "line")) (ETuple (EListLit) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "PComment") (EVar "cl")) (EVar "cc")) (EVar "t")) (EVar "st")) (EVar "rest"))) (EIf (EBinOp ">=" (EVar "cc") (EVar "col")) (EMatch (EApp (EVar "go") (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "PComment") (EVar "cl")) (EVar "cc")) (EVar "t")) (EVar "st")) (EVar "mine")) (EVar "left")))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "go") (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EVar "mine") (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "PComment") (EVar "cl")) (EVar "cc")) (EVar "t")) (EVar "st")) (EVar "left"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "withBound" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "withBound" ((PVar "b") (PVar "mk")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "commentBoundRef"))) (DoLet false false (PVar "narrowed") (EBinOp "&&" (EBinOp ">" (EVar "b") (ELit (LInt 0))) (EBinOp "<" (EVar "b") (EVar "saved")))) (DoExpr (EIf (EVar "narrowed") (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "b")) (ELit LUnit))) (DoLet false false (PVar "d") (EApp (EVar "mk") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "saved"))) (DoExpr (EVar "d"))))
(DTypeSig true "withinBrackets" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "withinBrackets" ((PVar "close") (PVar "mk")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "declBoundRef"))) (DoExpr (EIf (EBinOp ">" (EVar "close") (ELit (LInt 0))) (EApp (EApp (EVar "$setRef") (EVar "declBoundRef")) (ETuple (EVar "close") (EVar "True"))) (ELit LUnit))) (DoLet false false (PVar "d") (EApp (EApp (EVar "withBound") (EVar "close")) (EVar "mk"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "declBoundRef")) (EVar "saved"))) (DoExpr (EVar "d"))))
(DTypeSig true "noClaimRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "noClaimRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "noClaimDoc" (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Doc")))
(DFunDef false "noClaimDoc" ((PVar "mk")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "noClaimRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "noClaimRef")) (EVar "True"))) (DoLet false false (PVar "d") (EApp (EVar "mk") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "noClaimRef")) (EVar "saved"))) (DoExpr (EVar "d"))))
(DTypeSig true "pendingWithin" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "pendingWithin" ((PVar "lo") (PVar "hi")) (EApp (EApp (EApp (EVar "anyWithin") (EVar "lo")) (EVar "hi")) (EUnOp "!" (EVar "commentsRef"))))
(DTypeSig false "anyWithin" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyCon "Bool")))))
(DFunDef false "anyWithin" ((PVar "lo") (PVar "hi") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PVar "c") (PVar "rest"))) (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EApp (EVar "pcLine") (EVar "c")) (EVar "lo")) (EBinOp "<=" (EApp (EVar "pcLine") (EVar "c")) (EVar "hi"))) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
# MARK
(DUse false (UseGroup ("support" "util") ((mem "listLen" false))))
(DUse false (UseGroup ("tools" "printer_doc") ((mem "Doc" false))))
(DData Public "PComment" () ((variant "PComment" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "String") (TyCon "Bool")))) ())
(DTypeSig true "pcLine" (TyFun (TyCon "PComment") (TyCon "Int")))
(DFunDef false "pcLine" ((PCon "PComment" (PVar "l") PWild PWild PWild)) (EVar "l"))
(DTypeSig true "pcText" (TyFun (TyCon "PComment") (TyCon "String")))
(DFunDef false "pcText" ((PCon "PComment" PWild PWild (PVar "t") PWild)) (EVar "t"))
(DTypeSig false "pcCol" (TyFun (TyCon "PComment") (TyCon "Int")))
(DFunDef false "pcCol" ((PCon "PComment" PWild (PVar "c") PWild PWild)) (EVar "c"))
(DTypeSig false "pcStandalone" (TyFun (TyCon "PComment") (TyCon "Bool")))
(DFunDef false "pcStandalone" ((PCon "PComment" PWild PWild PWild (PVar "s"))) (EVar "s"))
(DTypeSig true "pcEndLine" (TyFun (TyCon "PComment") (TyCon "Int")))
(DFunDef false "pcEndLine" ((PCon "PComment" (PVar "l") PWild (PVar "t") PWild)) (EBinOp "+" (EVar "l") (EApp (EApp (EVar "countNewlines") (EApp (EVar "stringToChars") (EVar "t"))) (ELit (LInt 0)))))
(DTypeSig false "countNewlines" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "countNewlines" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (ELit (LInt 0)) (EIf (EBinOp "==" (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")) (ELit (LChar "\n"))) (EBinOp "+" (ELit (LInt 1)) (EApp (EApp (EVar "countNewlines") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EApp (EApp (EVar "countNewlines") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "commentsRef" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "PComment"))))
(DFunDef false "commentsRef" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "commentBoundRef" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "commentBoundRef" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig false "commentsUsedRef" (TyApp (TyCon "Ref") (TyCon "Int")))
(DFunDef false "commentsUsedRef" () (EApp (EVar "Ref") (ELit (LInt 0))))
(DTypeSig true "setComments" (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "setComments" ((PVar "cs") (PVar "bound")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EVar "cs"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "bound"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "declBoundRef")) (ETuple (EVar "bound") (EVar "False")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsUsedRef")) (ELit (LInt 0))))))
(DTypeSig true "declBoundRef" (TyApp (TyCon "Ref") (TyTuple (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "declBoundRef" () (EApp (EVar "Ref") (ETuple (ELit (LInt 0)) (EVar "False"))))
(DTypeSig true "takeLeftoverComments" (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "PComment"))))
(DFunDef false "takeLeftoverComments" (PWild) (EBlock (DoLet false false (PVar "cs") (EUnOp "!" (EVar "commentsRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EListLit))) (DoExpr (EVar "cs"))))
(DTypeSig true "commentsPlaced" (TyFun (TyCon "Unit") (TyCon "Int")))
(DFunDef false "commentsPlaced" (PWild) (EUnOp "!" (EVar "commentsUsedRef")))
(DTypeSig true "popBefore" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PComment"))))
(DFunDef false "popBefore" ((PVar "line")) (EBlock (DoLet false false (PVar "cs") (EUnOp "!" (EVar "commentsRef"))) (DoExpr (EMatch (EApp (EApp (EVar "spanBefore") (EVar "line")) (EVar "cs")) (arm (PTuple (PVar "mine") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsUsedRef")) (EBinOp "+" (EUnOp "!" (EVar "commentsUsedRef")) (EApp (EVar "listLen") (EVar "mine"))))) (DoExpr (EVar "mine"))))))))
(DTypeSig false "spanBefore" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyTuple (TyApp (TyCon "List") (TyCon "PComment")) (TyApp (TyCon "List") (TyCon "PComment"))))))
(DFunDef false "spanBefore" (PWild (PList)) (ETuple (EListLit) (EListLit)))
(DFunDef false "spanBefore" ((PVar "line") (PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp "<" (EApp (EVar "pcLine") (EVar "c")) (EVar "line")) (EMatch (EApp (EApp (EVar "spanBefore") (EVar "line")) (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EBinOp "::" (EVar "c") (EVar "mine")) (EVar "left")))) (EIf (EVar "otherwise") (ETuple (EListLit) (EBinOp "::" (EVar "c") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "popTrailingAt" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PComment")))))
(DFunDef false "popTrailingAt" ((PVar "line") (PVar "col")) (EBlock (DoLet false false (PVar "cs") (EUnOp "!" (EVar "commentsRef"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "partTrailing") (EVar "line")) (EVar "col")) (EVar "cs")) (arm (PTuple (PVar "mine") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsUsedRef")) (EBinOp "+" (EUnOp "!" (EVar "commentsUsedRef")) (EApp (EVar "listLen") (EVar "mine"))))) (DoExpr (EVar "mine"))))))))
(DTypeSig false "partTrailing" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyTuple (TyApp (TyCon "List") (TyCon "PComment")) (TyApp (TyCon "List") (TyCon "PComment")))))))
(DFunDef false "partTrailing" ((PVar "line") (PVar "col") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EListLit) (EListLit))) (clause ((PCons (PVar "c") (PVar "rest"))) (EIf (EBinOp ">" (EApp (EVar "pcLine") (EVar "c")) (EVar "line")) (ETuple (EListLit) (EBinOp "::" (EVar "c") (EVar "rest"))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "pcLine") (EVar "c")) (EVar "line")) (EApp (EVar "not") (EApp (EVar "pcStandalone") (EVar "c")))) (EBinOp ">=" (EApp (EVar "pcCol") (EVar "c")) (EVar "col"))) (EMatch (EApp (EVar "go") (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EBinOp "::" (EVar "c") (EVar "mine")) (EVar "left")))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "go") (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EVar "mine") (EBinOp "::" (EVar "c") (EVar "left"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "popDanglingBefore" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "PComment")))))
(DFunDef false "popDanglingBefore" ((PVar "line") (PVar "col")) (EBlock (DoLet false false (PVar "cs") (EUnOp "!" (EVar "commentsRef"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "partDangling") (EVar "line")) (EVar "col")) (EVar "cs")) (arm (PTuple (PVar "mine") (PVar "rest")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsRef")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentsUsedRef")) (EBinOp "+" (EUnOp "!" (EVar "commentsUsedRef")) (EApp (EVar "listLen") (EVar "mine"))))) (DoExpr (EVar "mine"))))))))
(DTypeSig false "partDangling" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyTuple (TyApp (TyCon "List") (TyCon "PComment")) (TyApp (TyCon "List") (TyCon "PComment")))))))
(DFunDef false "partDangling" ((PVar "line") (PVar "col") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ETuple (EListLit) (EListLit))) (clause ((PCons (PCon "PComment" (PVar "cl") (PVar "cc") (PVar "t") (PVar "st")) (PVar "rest"))) (EIf (EBinOp ">=" (EVar "cl") (EVar "line")) (ETuple (EListLit) (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "PComment") (EVar "cl")) (EVar "cc")) (EVar "t")) (EVar "st")) (EVar "rest"))) (EIf (EBinOp ">=" (EVar "cc") (EVar "col")) (EMatch (EApp (EVar "go") (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "PComment") (EVar "cl")) (EVar "cc")) (EVar "t")) (EVar "st")) (EVar "mine")) (EVar "left")))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "go") (EVar "rest")) (arm (PTuple (PVar "mine") (PVar "left")) () (ETuple (EVar "mine") (EBinOp "::" (EApp (EApp (EApp (EApp (EVar "PComment") (EVar "cl")) (EVar "cc")) (EVar "t")) (EVar "st")) (EVar "left"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "withBound" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "withBound" ((PVar "b") (PVar "mk")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "commentBoundRef"))) (DoLet false false (PVar "narrowed") (EBinOp "&&" (EBinOp ">" (EVar "b") (ELit (LInt 0))) (EBinOp "<" (EVar "b") (EVar "saved")))) (DoExpr (EIf (EVar "narrowed") (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "b")) (ELit LUnit))) (DoLet false false (PVar "d") (EApp (EVar "mk") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "commentBoundRef")) (EVar "saved"))) (DoExpr (EVar "d"))))
(DTypeSig true "withinBrackets" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Doc"))))
(DFunDef false "withinBrackets" ((PVar "close") (PVar "mk")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "declBoundRef"))) (DoExpr (EIf (EBinOp ">" (EVar "close") (ELit (LInt 0))) (EApp (EApp (EVar "$setRef") (EVar "declBoundRef")) (ETuple (EVar "close") (EVar "True"))) (ELit LUnit))) (DoLet false false (PVar "d") (EApp (EApp (EVar "withBound") (EVar "close")) (EVar "mk"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "declBoundRef")) (EVar "saved"))) (DoExpr (EVar "d"))))
(DTypeSig true "noClaimRef" (TyApp (TyCon "Ref") (TyCon "Bool")))
(DFunDef false "noClaimRef" () (EApp (EVar "Ref") (EVar "False")))
(DTypeSig true "noClaimDoc" (TyFun (TyFun (TyCon "Unit") (TyCon "Doc")) (TyCon "Doc")))
(DFunDef false "noClaimDoc" ((PVar "mk")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EVar "noClaimRef"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "noClaimRef")) (EVar "True"))) (DoLet false false (PVar "d") (EApp (EVar "mk") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "noClaimRef")) (EVar "saved"))) (DoExpr (EVar "d"))))
(DTypeSig true "pendingWithin" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "pendingWithin" ((PVar "lo") (PVar "hi")) (EApp (EApp (EApp (EVar "anyWithin") (EVar "lo")) (EVar "hi")) (EUnOp "!" (EVar "commentsRef"))))
(DTypeSig false "anyWithin" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "PComment")) (TyCon "Bool")))))
(DFunDef false "anyWithin" ((PVar "lo") (PVar "hi") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "False")) (clause ((PCons (PVar "c") (PVar "rest"))) (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EApp (EVar "pcLine") (EVar "c")) (EVar "lo")) (EBinOp "<=" (EApp (EVar "pcLine") (EVar "c")) (EVar "hi"))) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
