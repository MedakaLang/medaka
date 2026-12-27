# META
source_lines=135
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_folding.mdk — what an editor may fold: a declaration and each block
-- in it, a bracket and a string over several lines, a comment, and the imports.  It is
-- read off the tokens, so a source in the middle of an edit has its folds too.

import frontend.lexer.{
  Token(..), collectComments, commentCol, commentLine, commentText,
  tokenizeWithOffsetPairs
}
import json.{Json(..), jArray, jObject}
import list.{sortOn, uniqueOn, zip}
import string.{split}
import support.source_index.{lineStartIndex, lineStartsOfChars}

{- | Lines of a source, from 0, the last included.  [foKind] is the kind an editor has a
   command for: `comment` or `imports`. -}
public export data Fold = Fold {
  foFirst : Int,
  foLast : Int,
  foKind : Option String,
} deriving (Eq, Debug)

{- | The folds of [src] by their first line, of which each has one.

   > map (f => (f.foFirst, f.foLast)) (foldsOf "f x =\n  let y = [\n    1,\n  ]\n  y\n\na = 1\n")
   [(0, 4), (1, 3)] -}
export
foldsOf : String -> List Fold
foldsOf src =
  let (tokens, offsets) = tokenizeWithOffsetPairs src
  let starts = lineStartsOfChars (stringToChars src)
  let line offset = lineStartIndex starts offset
  let placed =
    map
      ((token, (start, end)) => (token, line start, line (max start (end - 1))))
      (zip tokens offsets)
  byLine (importFolds placed ++ blockFolds placed ++ commentFolds src)

-- Those of [folds] over several lines, of each first line the longest.
byLine : List Fold -> List Fold
byLine folds =
  folds
    |> filter (f => f.foLast > f.foFirst)
    |> sortOn (f => (f.foFirst, 0 - f.foLast))
    |> uniqueOn (f => f.foFirst)

-- A token with the lines it starts and ends on.
type Placed = (Token, Int, Int)

plain : Int -> Int -> Fold
plain first last' = Fold { foFirst = first, foLast = last', foKind = None }

-- The folds of the indentations, the brackets and the strings.  An open one is held by
-- the line that leads to it; one that nothing closes yet has no fold.
blockFolds : List Placed -> List Fold
blockFolds tokens = go [] 0 [] tokens
  where
    go _ _ folds [] = folds
    go opened before folds ((token, first, last') :: rest) = match token
      TIndent => go ((False, before) :: opened) before folds rest
      TLParen | TLBracket | TLBracketTight | TLBrace | TDotLBrace | TLArray | TInterpOpen _ =>
        go ((True, first) :: opened) last' folds rest
      TDedent => match opened
        (False, from) :: outer =>
          go outer before (plain from before :: folds) rest
        _ => go opened before folds rest
      TRParen | TRBracket | TRBrace | TRArray | TInterpEnd _ =>
        match dropBlocks opened
          (_, from) :: outer => go outer last' (plain from last' :: folds) rest
          [] => go opened last' folds rest
      TString _ => go opened last' (plain first last' :: folds) rest
      TNewline | TEof => go opened before folds rest
      _ => go opened last' folds rest
    dropBlocks ((False, _) :: rest) = dropBlocks rest
    dropBlocks opened = opened

-- The imports that follow one another, as one fold.
importFolds : List Placed -> List Fold
importFolds = go None
  where
    go held [] = toList held
    go held ((token, first, _) :: rest) = match token
      TImport =>
        let (end, after) = statementEnd first rest
        go (Some (grown held first end)) after
      TExport if startsImport rest => match rest
        (_, line, _) :: more =>
          let (end, after) = statementEnd line more
          go (Some (grown held first end)) after
        [] => toList held
      TNewline => go held rest
      _ => toList held
    startsImport ((TImport, _, _) :: _) = True
    startsImport _ = False
    grown held first end = Fold {
      foFirst = option first (f => f.foFirst) held,
      foLast = end,
      foKind = Some "imports",
    }

-- The line a statement ends on, and the tokens after it.
statementEnd : Int -> List Placed -> (Int, List Placed)
statementEnd end ((token, _, last') :: rest)
  | token == TNewline || token == TEof = (end, rest)
  | otherwise = statementEnd last' rest
statementEnd end [] = (end, [])

-- Comment lines that follow one another, and each comment over several lines.
commentFolds : String -> List Fold
commentFolds src = go None (collectComments src)
  where
    go held [] = toList (map snd held)
    go held (c :: rest) =
      let first = commentLine c - 1
      let end = first + length (split "\n" (commentText c)) - 1
      match held
        Some (col, fold') if col == commentCol c && fold'.foLast + 1 == first =>
          go (Some (col, { fold' | foLast = end })) rest
        _ =>
          let made =
            Fold { foFirst = first, foLast = end, foKind = Some "comment" }
          toList (map snd held) ++ go (Some (commentCol c, made)) rest

{- | The folds of a document as the `FoldingRange[]` of the protocol.  [texts] are its
   text and that text with what does not parse left out: a bracket that nothing closes
   takes the layout from what is below it. -}
export
foldingRanges : List String -> Json
foldingRanges texts =
  jArray
    (map
      (f =>
        jObject
          ([("startLine", JInt f.foFirst), ("endLine", JInt f.foLast)]
            ++ map (kind => ("kind", JString kind)) (toList f.foKind)))
      (byLine (flatMap foldsOf texts)))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "collectComments" false) (mem "commentCol" false) (mem "commentLine" false) (mem "commentText" false) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false) (mem "uniqueOn" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "split" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "lineStartIndex" false) (mem "lineStartsOfChars" false))))
(DData Public "Fold" () ((variant "Fold" (ConNamed (field "foFirst" (TyCon "Int")) (field "foLast" (TyCon "Int")) (field "foKind" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Fold")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Fold" ((rf "foFirst" (PVar "$der$a0")) (rf "foLast" (PVar "$der$a1")) (rf "foKind" (PVar "$der$a2"))) false) (PRec "Fold" ((rf "foFirst" (PVar "$der$b0")) (rf "foLast" (PVar "$der$b1")) (rf "foKind" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Fold")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Fold" ((rf "foFirst" (PVar "$der$a0")) (rf "foLast" (PVar "$der$a1")) (rf "foKind" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Fold {")) (ELit (LString " foFirst = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", foLast = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", foKind = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "foldsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Fold"))))
(DFunDef false "foldsOf" ((PVar "src")) (EBlock (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoLet false false (PVar "starts") (EApp (EVar "lineStartsOfChars") (EApp (EVar "stringToChars") (EVar "src")))) (DoLet false true (PVar "line") (ELam ((PVar "offset")) (EApp (EApp (EVar "lineStartIndex") (EVar "starts")) (EVar "offset")))) (DoLet false false (PVar "placed") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "token") (PTuple (PVar "start") (PVar "end")))) (ETuple (EVar "token") (EApp (EVar "line") (EVar "start")) (EApp (EVar "line") (EApp (EApp (EVar "max") (EVar "start")) (EBinOp "-" (EVar "end") (ELit (LInt 1)))))))) (EApp (EApp (EVar "zip") (EVar "tokens")) (EVar "offsets")))) (DoExpr (EApp (EVar "byLine") (EBinOp "++" (EBinOp "++" (EApp (EVar "importFolds") (EVar "placed")) (EApp (EVar "blockFolds") (EVar "placed"))) (EApp (EVar "commentFolds") (EVar "src")))))))
(DTypeSig false "byLine" (TyFun (TyApp (TyCon "List") (TyCon "Fold")) (TyApp (TyCon "List") (TyCon "Fold"))))
(DFunDef false "byLine" ((PVar "folds")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "folds") (EApp (EVar "filter") (ELam ((PVar "f")) (EBinOp ">" (EFieldAccess (EVar "f") "foLast") (EFieldAccess (EVar "f") "foFirst"))))) (EApp (EVar "sortOn") (ELam ((PVar "f")) (ETuple (EFieldAccess (EVar "f") "foFirst") (EBinOp "-" (ELit (LInt 0)) (EFieldAccess (EVar "f") "foLast")))))) (EApp (EVar "uniqueOn") (ELam ((PVar "f")) (EFieldAccess (EVar "f") "foFirst")))))
(DTypeAlias false "Placed" () (TyTuple (TyCon "Token") (TyCon "Int") (TyCon "Int")))
(DTypeSig false "plain" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Fold"))))
(DFunDef false "plain" ((PVar "first") (PVar "last'")) (ERecordCreate "Fold" ((fa "foFirst" (EVar "first")) (fa "foLast" (EVar "last'")) (fa "foKind" (EVar "None")))))
(DTypeSig false "blockFolds" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyApp (TyCon "List") (TyCon "Fold"))))
(DFunDef false "blockFolds" ((PVar "tokens")) (ELetGroup ((lgb "go" (clause (PWild PWild (PVar "folds") (PList)) (EVar "folds")) (clause ((PVar "opened") (PVar "before") (PVar "folds") (PCons (PTuple (PVar "token") (PVar "first") (PVar "last'")) (PVar "rest"))) (EMatch (EVar "token") (arm (PCon "TIndent") () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "::" (ETuple (EVar "False") (EVar "before")) (EVar "opened"))) (EVar "before")) (EVar "folds")) (EVar "rest"))) (arm (POr (PCon "TLParen") (PCon "TLBracket") (PCon "TLBracketTight") (PCon "TLBrace") (PCon "TDotLBrace") (PCon "TLArray") (PCon "TInterpOpen" PWild)) () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "::" (ETuple (EVar "True") (EVar "first")) (EVar "opened"))) (EVar "last'")) (EVar "folds")) (EVar "rest"))) (arm (PCon "TDedent") () (EMatch (EVar "opened") (arm (PCons (PTuple (PCon "False") (PVar "from")) (PVar "outer")) () (EApp (EApp (EApp (EApp (EVar "go") (EVar "outer")) (EVar "before")) (EBinOp "::" (EApp (EApp (EVar "plain") (EVar "from")) (EVar "before")) (EVar "folds"))) (EVar "rest"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "go") (EVar "opened")) (EVar "before")) (EVar "folds")) (EVar "rest"))))) (arm (POr (PCon "TRParen") (PCon "TRBracket") (PCon "TRBrace") (PCon "TRArray") (PCon "TInterpEnd" PWild)) () (EMatch (EApp (EVar "dropBlocks") (EVar "opened")) (arm (PCons (PTuple PWild (PVar "from")) (PVar "outer")) () (EApp (EApp (EApp (EApp (EVar "go") (EVar "outer")) (EVar "last'")) (EBinOp "::" (EApp (EApp (EVar "plain") (EVar "from")) (EVar "last'")) (EVar "folds"))) (EVar "rest"))) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "go") (EVar "opened")) (EVar "last'")) (EVar "folds")) (EVar "rest"))))) (arm (PCon "TString" PWild) () (EApp (EApp (EApp (EApp (EVar "go") (EVar "opened")) (EVar "last'")) (EBinOp "::" (EApp (EApp (EVar "plain") (EVar "first")) (EVar "last'")) (EVar "folds"))) (EVar "rest"))) (arm (POr (PCon "TNewline") (PCon "TEof")) () (EApp (EApp (EApp (EApp (EVar "go") (EVar "opened")) (EVar "before")) (EVar "folds")) (EVar "rest"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "go") (EVar "opened")) (EVar "last'")) (EVar "folds")) (EVar "rest")))))) (lgb "dropBlocks" (clause ((PCons (PTuple (PCon "False") PWild) (PVar "rest"))) (EApp (EVar "dropBlocks") (EVar "rest"))) (clause ((PVar "opened")) (EVar "opened")))) (EApp (EApp (EApp (EApp (EVar "go") (EListLit)) (ELit (LInt 0))) (EListLit)) (EVar "tokens"))))
(DTypeSig false "importFolds" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyApp (TyCon "List") (TyCon "Fold"))))
(DFunDef false "importFolds" () (ELetGroup ((lgb "go" (clause ((PVar "held") (PList)) (EApp (EVar "toList") (EVar "held"))) (clause ((PVar "held") (PCons (PTuple (PVar "token") (PVar "first") PWild) (PVar "rest"))) (EMatch (EVar "token") (arm (PCon "TImport") () (EBlock (DoLet false false (PTuple (PVar "end") (PVar "after")) (EApp (EApp (EVar "statementEnd") (EVar "first")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "grown") (EVar "held")) (EVar "first")) (EVar "end")))) (EVar "after"))))) (arm (PCon "TExport") ((GBool (EApp (EVar "startsImport") (EVar "rest")))) (EMatch (EVar "rest") (arm (PCons (PTuple PWild (PVar "line") PWild) (PVar "more")) () (EBlock (DoLet false false (PTuple (PVar "end") (PVar "after")) (EApp (EApp (EVar "statementEnd") (EVar "line")) (EVar "more"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "grown") (EVar "held")) (EVar "first")) (EVar "end")))) (EVar "after"))))) (arm (PList) () (EApp (EVar "toList") (EVar "held"))))) (arm (PCon "TNewline") () (EApp (EApp (EVar "go") (EVar "held")) (EVar "rest"))) (arm PWild () (EApp (EVar "toList") (EVar "held")))))) (lgb "startsImport" (clause ((PCons (PTuple (PCon "TImport") PWild PWild) PWild)) (EVar "True")) (clause (PWild) (EVar "False"))) (lgb "grown" (clause ((PVar "held") (PVar "first") (PVar "end")) (ERecordCreate "Fold" ((fa "foFirst" (EApp (EApp (EApp (EVar "option") (EVar "first")) (ELam ((PVar "f")) (EFieldAccess (EVar "f") "foFirst"))) (EVar "held"))) (fa "foLast" (EVar "end")) (fa "foKind" (EApp (EVar "Some") (ELit (LString "imports"))))))))) (EApp (EVar "go") (EVar "None"))))
(DTypeSig false "statementEnd" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Placed"))))))
(DFunDef false "statementEnd" ((PVar "end") (PCons (PTuple (PVar "token") PWild (PVar "last'")) (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "token") (EVar "TNewline")) (EBinOp "==" (EVar "token") (EVar "TEof"))) (ETuple (EVar "end") (EVar "rest")) (EIf (EVar "otherwise") (EApp (EApp (EVar "statementEnd") (EVar "last'")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "statementEnd" ((PVar "end") (PList)) (ETuple (EVar "end") (EListLit)))
(DTypeSig false "commentFolds" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Fold"))))
(DFunDef false "commentFolds" ((PVar "src")) (ELetGroup ((lgb "go" (clause ((PVar "held") (PList)) (EApp (EVar "toList") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "held")))) (clause ((PVar "held") (PCons (PVar "c") (PVar "rest"))) (EBlock (DoLet false false (PVar "first") (EBinOp "-" (EApp (EVar "commentLine") (EVar "c")) (ELit (LInt 1)))) (DoLet false false (PVar "end") (EBinOp "-" (EBinOp "+" (EVar "first") (EApp (EVar "length") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "commentText") (EVar "c"))))) (ELit (LInt 1)))) (DoExpr (EMatch (EVar "held") (arm (PCon "Some" (PTuple (PVar "col") (PVar "fold'"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "col") (EApp (EVar "commentCol") (EVar "c"))) (EBinOp "==" (EBinOp "+" (EFieldAccess (EVar "fold'") "foLast") (ELit (LInt 1))) (EVar "first"))))) (EApp (EApp (EVar "go") (EApp (EVar "Some") (ETuple (EVar "col") (ERecordUpdate (EVar "fold'") ((fa "foLast" (EVar "end"))))))) (EVar "rest"))) (arm PWild () (EBlock (DoLet false false (PVar "made") (ERecordCreate "Fold" ((fa "foFirst" (EVar "first")) (fa "foLast" (EVar "end")) (fa "foKind" (EApp (EVar "Some") (ELit (LString "comment"))))))) (DoExpr (EBinOp "++" (EApp (EVar "toList") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "held"))) (EApp (EApp (EVar "go") (EApp (EVar "Some") (ETuple (EApp (EVar "commentCol") (EVar "c")) (EVar "made")))) (EVar "rest")))))))))))) (EApp (EApp (EVar "go") (EVar "None")) (EApp (EVar "collectComments") (EVar "src")))))
(DTypeSig true "foldingRanges" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Json")))
(DFunDef false "foldingRanges" ((PVar "texts")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PVar "f")) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "startLine")) (EApp (EVar "JInt") (EFieldAccess (EVar "f") "foFirst"))) (ETuple (ELit (LString "endLine")) (EApp (EVar "JInt") (EFieldAccess (EVar "f") "foLast")))) (EApp (EApp (EVar "map") (ELam ((PVar "kind")) (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (EVar "kind"))))) (EApp (EVar "toList") (EFieldAccess (EVar "f") "foKind"))))))) (EApp (EVar "byLine") (EApp (EApp (EVar "flatMap") (EVar "foldsOf")) (EVar "texts"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "collectComments" false) (mem "commentCol" false) (mem "commentLine" false) (mem "commentText" false) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false) (mem "uniqueOn" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "split" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "lineStartIndex" false) (mem "lineStartsOfChars" false))))
(DData Public "Fold" () ((variant "Fold" (ConNamed (field "foFirst" (TyCon "Int")) (field "foLast" (TyCon "Int")) (field "foKind" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Fold")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Fold" ((rf "foFirst" (PVar "$der$a0")) (rf "foLast" (PVar "$der$a1")) (rf "foKind" (PVar "$der$a2"))) false) (PRec "Fold" ((rf "foFirst" (PVar "$der$b0")) (rf "foLast" (PVar "$der$b1")) (rf "foKind" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Fold")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Fold" ((rf "foFirst" (PVar "$der$a0")) (rf "foLast" (PVar "$der$a1")) (rf "foKind" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Fold {")) (ELit (LString " foFirst = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", foLast = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", foKind = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "foldsOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Fold"))))
(DFunDef false "foldsOf" ((PVar "src")) (EBlock (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoLet false false (PVar "starts") (EApp (EVar "lineStartsOfChars") (EApp (EVar "stringToChars") (EVar "src")))) (DoLet false true (PVar "line") (ELam ((PVar "offset")) (EApp (EApp (EVar "lineStartIndex") (EVar "starts")) (EVar "offset")))) (DoLet false false (PVar "placed") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "token") (PTuple (PVar "start") (PVar "end")))) (ETuple (EVar "token") (EApp (EVar "line") (EVar "start")) (EApp (EVar "line") (EApp (EApp (EMethodRef "max") (EVar "start")) (EBinOp "-" (EVar "end") (ELit (LInt 1)))))))) (EApp (EApp (EVar "zip") (EVar "tokens")) (EVar "offsets")))) (DoExpr (EApp (EVar "byLine") (EBinOp "++" (EBinOp "++" (EApp (EVar "importFolds") (EVar "placed")) (EApp (EVar "blockFolds") (EVar "placed"))) (EApp (EVar "commentFolds") (EVar "src")))))))
(DTypeSig false "byLine" (TyFun (TyApp (TyCon "List") (TyCon "Fold")) (TyApp (TyCon "List") (TyCon "Fold"))))
(DFunDef false "byLine" ((PVar "folds")) (EBinOp "|>" (EBinOp "|>" (EBinOp "|>" (EVar "folds") (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EBinOp ">" (EFieldAccess (EVar "f") "foLast") (EFieldAccess (EVar "f") "foFirst"))))) (EApp (EVar "sortOn") (ELam ((PVar "f")) (ETuple (EFieldAccess (EVar "f") "foFirst") (EBinOp "-" (ELit (LInt 0)) (EFieldAccess (EVar "f") "foLast")))))) (EApp (EVar "uniqueOn") (ELam ((PVar "f")) (EFieldAccess (EVar "f") "foFirst")))))
(DTypeAlias false "Placed" () (TyTuple (TyCon "Token") (TyCon "Int") (TyCon "Int")))
(DTypeSig false "plain" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Fold"))))
(DFunDef false "plain" ((PVar "first") (PVar "last'")) (ERecordCreate "Fold" ((fa "foFirst" (EVar "first")) (fa "foLast" (EVar "last'")) (fa "foKind" (EVar "None")))))
(DTypeSig false "blockFolds" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyApp (TyCon "List") (TyCon "Fold"))))
(DFunDef false "blockFolds" ((PVar "tokens")) (ELetGroup ((lgb "go" (clause (PWild PWild (PVar "folds") (PList)) (EVar "folds")) (clause ((PVar "opened") (PVar "before") (PVar "folds") (PCons (PTuple (PVar "token") (PVar "first") (PVar "last'")) (PVar "rest"))) (EMatch (EVar "token") (arm (PCon "TIndent") () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "::" (ETuple (EVar "False") (EVar "before")) (EVar "opened"))) (EVar "before")) (EVar "folds")) (EVar "rest"))) (arm (POr (PCon "TLParen") (PCon "TLBracket") (PCon "TLBracketTight") (PCon "TLBrace") (PCon "TDotLBrace") (PCon "TLArray") (PCon "TInterpOpen" PWild)) () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "::" (ETuple (EVar "True") (EVar "first")) (EVar "opened"))) (EVar "last'")) (EVar "folds")) (EVar "rest"))) (arm (PCon "TDedent") () (EMatch (EVar "opened") (arm (PCons (PTuple (PCon "False") (PVar "from")) (PVar "outer")) () (EApp (EApp (EApp (EApp (EVar "go") (EVar "outer")) (EVar "before")) (EBinOp "::" (EApp (EApp (EVar "plain") (EVar "from")) (EVar "before")) (EVar "folds"))) (EVar "rest"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "go") (EVar "opened")) (EVar "before")) (EVar "folds")) (EVar "rest"))))) (arm (POr (PCon "TRParen") (PCon "TRBracket") (PCon "TRBrace") (PCon "TRArray") (PCon "TInterpEnd" PWild)) () (EMatch (EApp (EVar "dropBlocks") (EVar "opened")) (arm (PCons (PTuple PWild (PVar "from")) (PVar "outer")) () (EApp (EApp (EApp (EApp (EVar "go") (EVar "outer")) (EVar "last'")) (EBinOp "::" (EApp (EApp (EVar "plain") (EVar "from")) (EVar "last'")) (EVar "folds"))) (EVar "rest"))) (arm (PList) () (EApp (EApp (EApp (EApp (EVar "go") (EVar "opened")) (EVar "last'")) (EVar "folds")) (EVar "rest"))))) (arm (PCon "TString" PWild) () (EApp (EApp (EApp (EApp (EVar "go") (EVar "opened")) (EVar "last'")) (EBinOp "::" (EApp (EApp (EVar "plain") (EVar "first")) (EVar "last'")) (EVar "folds"))) (EVar "rest"))) (arm (POr (PCon "TNewline") (PCon "TEof")) () (EApp (EApp (EApp (EApp (EVar "go") (EVar "opened")) (EVar "before")) (EVar "folds")) (EVar "rest"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "go") (EVar "opened")) (EVar "last'")) (EVar "folds")) (EVar "rest")))))) (lgb "dropBlocks" (clause ((PCons (PTuple (PCon "False") PWild) (PVar "rest"))) (EApp (EVar "dropBlocks") (EVar "rest"))) (clause ((PVar "opened")) (EVar "opened")))) (EApp (EApp (EApp (EApp (EVar "go") (EListLit)) (ELit (LInt 0))) (EListLit)) (EVar "tokens"))))
(DTypeSig false "importFolds" (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyApp (TyCon "List") (TyCon "Fold"))))
(DFunDef false "importFolds" () (ELetGroup ((lgb "go" (clause ((PVar "held") (PList)) (EApp (EMethodRef "toList") (EVar "held"))) (clause ((PVar "held") (PCons (PTuple (PVar "token") (PVar "first") PWild) (PVar "rest"))) (EMatch (EVar "token") (arm (PCon "TImport") () (EBlock (DoLet false false (PTuple (PVar "end") (PVar "after")) (EApp (EApp (EVar "statementEnd") (EVar "first")) (EVar "rest"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "grown") (EVar "held")) (EVar "first")) (EVar "end")))) (EVar "after"))))) (arm (PCon "TExport") ((GBool (EApp (EVar "startsImport") (EVar "rest")))) (EMatch (EVar "rest") (arm (PCons (PTuple PWild (PVar "line") PWild) (PVar "more")) () (EBlock (DoLet false false (PTuple (PVar "end") (PVar "after")) (EApp (EApp (EVar "statementEnd") (EVar "line")) (EVar "more"))) (DoExpr (EApp (EApp (EVar "go") (EApp (EVar "Some") (EApp (EApp (EApp (EVar "grown") (EVar "held")) (EVar "first")) (EVar "end")))) (EVar "after"))))) (arm (PList) () (EApp (EMethodRef "toList") (EVar "held"))))) (arm (PCon "TNewline") () (EApp (EApp (EVar "go") (EVar "held")) (EVar "rest"))) (arm PWild () (EApp (EMethodRef "toList") (EVar "held")))))) (lgb "startsImport" (clause ((PCons (PTuple (PCon "TImport") PWild PWild) PWild)) (EVar "True")) (clause (PWild) (EVar "False"))) (lgb "grown" (clause ((PVar "held") (PVar "first") (PVar "end")) (ERecordCreate "Fold" ((fa "foFirst" (EApp (EApp (EApp (EVar "option") (EVar "first")) (ELam ((PVar "f")) (EFieldAccess (EVar "f") "foFirst"))) (EVar "held"))) (fa "foLast" (EVar "end")) (fa "foKind" (EApp (EVar "Some") (ELit (LString "imports"))))))))) (EApp (EVar "go") (EVar "None"))))
(DTypeSig false "statementEnd" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Placed")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Placed"))))))
(DFunDef false "statementEnd" ((PVar "end") (PCons (PTuple (PVar "token") PWild (PVar "last'")) (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "==" (EVar "token") (EVar "TNewline")) (EBinOp "==" (EVar "token") (EVar "TEof"))) (ETuple (EVar "end") (EVar "rest")) (EIf (EVar "otherwise") (EApp (EApp (EVar "statementEnd") (EVar "last'")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "statementEnd" ((PVar "end") (PList)) (ETuple (EVar "end") (EListLit)))
(DTypeSig false "commentFolds" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Fold"))))
(DFunDef false "commentFolds" ((PVar "src")) (ELetGroup ((lgb "go" (clause ((PVar "held") (PList)) (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "held")))) (clause ((PVar "held") (PCons (PVar "c") (PVar "rest"))) (EBlock (DoLet false false (PVar "first") (EBinOp "-" (EApp (EVar "commentLine") (EVar "c")) (ELit (LInt 1)))) (DoLet false false (PVar "end") (EBinOp "-" (EBinOp "+" (EVar "first") (EApp (EMethodRef "length") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "commentText") (EVar "c"))))) (ELit (LInt 1)))) (DoExpr (EMatch (EVar "held") (arm (PCon "Some" (PTuple (PVar "col") (PVar "fold'"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "col") (EApp (EVar "commentCol") (EVar "c"))) (EBinOp "==" (EBinOp "+" (EFieldAccess (EVar "fold'") "foLast") (ELit (LInt 1))) (EVar "first"))))) (EApp (EApp (EVar "go") (EApp (EVar "Some") (ETuple (EVar "col") (ERecordUpdate (EVar "fold'") ((fa "foLast" (EVar "end"))))))) (EVar "rest"))) (arm PWild () (EBlock (DoLet false false (PVar "made") (ERecordCreate "Fold" ((fa "foFirst" (EVar "first")) (fa "foLast" (EVar "end")) (fa "foKind" (EApp (EVar "Some") (ELit (LString "comment"))))))) (DoExpr (EBinOp "++" (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "held"))) (EApp (EApp (EVar "go") (EApp (EVar "Some") (ETuple (EApp (EVar "commentCol") (EVar "c")) (EVar "made")))) (EVar "rest")))))))))))) (EApp (EApp (EVar "go") (EVar "None")) (EApp (EVar "collectComments") (EVar "src")))))
(DTypeSig true "foldingRanges" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Json")))
(DFunDef false "foldingRanges" ((PVar "texts")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (EApp (EVar "jObject") (EBinOp "++" (EListLit (ETuple (ELit (LString "startLine")) (EApp (EVar "JInt") (EFieldAccess (EVar "f") "foFirst"))) (ETuple (ELit (LString "endLine")) (EApp (EVar "JInt") (EFieldAccess (EVar "f") "foLast")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "kind")) (ETuple (ELit (LString "kind")) (EApp (EVar "JString") (EVar "kind"))))) (EApp (EMethodRef "toList") (EFieldAccess (EVar "f") "foKind"))))))) (EApp (EVar "byLine") (EApp (EApp (EDictApp "flatMap") (EVar "foldsOf")) (EVar "texts"))))))
