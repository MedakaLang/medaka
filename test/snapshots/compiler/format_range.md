# META
source_lines=64
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/format_range.mdk — the formatter's edits for some lines of a source: the
-- declarations there become what they are in the formatted file, and nothing else changes.

import frontend.lexer.{tokenizeWithOffsetPairs}
import frontend.parser.{
  declPosEndLine, declPosLine, parseWithPositionsOpt, positionsDecls
}
import list.{drop, take, zip}
import string.{contains, join, split}
import tools.fmt.{formatSourceChecked}
import tools.source_edits.{Replacement(..)}
import tools.source_tokens.{lastLineOf}
import tools.text_edits.{lineEdits}

{- | The replacements, from one offset up to another, that format each declaration of
   [src] with a line from [first] to [last'], counted from 1.  There are none where the
   file, so changed, would format to another text than it does now, and none when it does
   not parse.

   > rangeEdits "a=1\nb=2\nc=3\n" 2 2
   [Replacement { from = 4, to = 8, text = "b = 2\n" }] -}
export
rangeEdits : String -> Int -> Int -> List Replacement
rangeEdits src first last' = optionOr [] (do
  whole <- formatted src
  before <- declarationLines src
  after <- declarationLines whole
  let rows = split "\n" src
  let wholeRows = split "\n" whole
  let eol = if contains "\r\n" src then "\r" else ""
  let taken (from, to) =
    map
      (row => "\{row}\{eol}")
      (take (to - from + 1) (drop (from - 1) wholeRows))
  let go line pairs left = match pairs
    [] => left
    ((from, to), new) :: rest =>
      let (kept, more) = (take (from - line) left, drop (to + 1 - line) left)
      let own =
        if from <= last' && to >= first then
          taken new
        else
          take (to + 1 - from) (drop (from - line) left)
      kept ++ own ++ go (to + 1) rest more
  let out = join "\n" (go 1 (zip before after) rows)
  if length before == length after && formatted out == Some whole then
    Some (lineEdits src out)
  else
    None)

formatted : String -> Option String
formatted src = match tokenizeWithOffsetPairs src
  (tokens, offsets) => toOption (formatSourceChecked src tokens offsets)

-- The first and the last line of each declaration.
declarationLines : String -> Option (List (Int, Int))
declarationLines src = do
  (_, positions) <- parseWithPositionsOpt src
  let (tokens, offsets) = tokenizeWithOffsetPairs src
  let end = lastLineOf src tokens offsets
  Some
    (map
      (p => (declPosLine p, end (declPosEndLine p)))
      (positionsDecls positions))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "declPosEndLine" false) (mem "declPosLine" false) (mem "parseWithPositionsOpt" false) (mem "positionsDecls" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "join" false) (mem "split" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false))))
(DUse false (UseGroup ("tools" "source_edits") ((mem "Replacement" true))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "lastLineOf" false))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "lineEdits" false))))
(DTypeSig true "rangeEdits" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Replacement"))))))
(DFunDef false "rangeEdits" ((PVar "src") (PVar "first") (PVar "last'")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "formatted") (EVar "src"))) (ELam ((PVar "whole")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "declarationLines") (EVar "src"))) (ELam ((PVar "before")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "declarationLines") (EVar "whole"))) (ELam ((PVar "after")) (ELet false (PVar "rows") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "src")) (ELet false (PVar "wholeRows") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "whole")) (ELet false (PVar "eol") (EIf (EApp (EApp (EVar "contains") (ELit (LString "\r\n"))) (EVar "src")) (ELit (LString "\r")) (ELit (LString ""))) (ELet false (PVar "taken") (ELam ((PTuple (PVar "from") (PVar "to"))) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "row"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "eol"))) (ELit (LString ""))))) (EApp (EApp (EVar "take") (EBinOp "+" (EBinOp "-" (EVar "to") (EVar "from")) (ELit (LInt 1)))) (EApp (EApp (EVar "drop") (EBinOp "-" (EVar "from") (ELit (LInt 1)))) (EVar "wholeRows"))))) (ELet false (PVar "go") (ELam ((PVar "line")) (ELam ((PVar "pairs")) (ELam ((PVar "left")) (EMatch (EVar "pairs") (arm (PList) () (EVar "left")) (arm (PCons (PTuple (PTuple (PVar "from") (PVar "to")) (PVar "new")) (PVar "rest")) () (EBlock (DoLet false false (PTuple (PVar "kept") (PVar "more")) (ETuple (EApp (EApp (EVar "take") (EBinOp "-" (EVar "from") (EVar "line"))) (EVar "left")) (EApp (EApp (EVar "drop") (EBinOp "-" (EBinOp "+" (EVar "to") (ELit (LInt 1))) (EVar "line"))) (EVar "left")))) (DoLet false false (PVar "own") (EIf (EBinOp "&&" (EBinOp "<=" (EVar "from") (EVar "last'")) (EBinOp ">=" (EVar "to") (EVar "first"))) (EApp (EVar "taken") (EVar "new")) (EApp (EApp (EVar "take") (EBinOp "-" (EBinOp "+" (EVar "to") (ELit (LInt 1))) (EVar "from"))) (EApp (EApp (EVar "drop") (EBinOp "-" (EVar "from") (EVar "line"))) (EVar "left"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "kept") (EVar "own")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "to") (ELit (LInt 1)))) (EVar "rest")) (EVar "more")))))))))) (ELet false (PVar "out") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 1))) (EApp (EApp (EVar "zip") (EVar "before")) (EVar "after"))) (EVar "rows"))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "length") (EVar "before")) (EApp (EVar "length") (EVar "after"))) (EBinOp "==" (EApp (EVar "formatted") (EVar "out")) (EApp (EVar "Some") (EVar "whole")))) (EApp (EVar "Some") (EApp (EApp (EVar "lineEdits") (EVar "src")) (EVar "out"))) (EVar "None"))))))))))))))))
(DTypeSig false "formatted" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "formatted" ((PVar "src")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "tokens") (PVar "offsets")) () (EApp (EVar "toOption") (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "tokens")) (EVar "offsets"))))))
(DTypeSig false "declarationLines" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "declarationLines" ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseWithPositionsOpt") (EVar "src"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "positions")) () (ELet false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (ELet false (PVar "end") (EApp (EApp (EApp (EVar "lastLineOf") (EVar "src")) (EVar "tokens")) (EVar "offsets")) (EApp (EVar "Some") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "declPosLine") (EVar "p")) (EApp (EVar "end") (EApp (EVar "declPosEndLine") (EVar "p")))))) (EApp (EVar "positionsDecls") (EVar "positions")))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "declPosEndLine" false) (mem "declPosLine" false) (mem "parseWithPositionsOpt" false) (mem "positionsDecls" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "join" false) (mem "split" false))))
(DUse false (UseGroup ("tools" "fmt") ((mem "formatSourceChecked" false))))
(DUse false (UseGroup ("tools" "source_edits") ((mem "Replacement" true))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "lastLineOf" false))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "lineEdits" false))))
(DTypeSig true "rangeEdits" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Replacement"))))))
(DFunDef false "rangeEdits" ((PVar "src") (PVar "first") (PVar "last'")) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "formatted") (EVar "src"))) (ELam ((PVar "whole")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "declarationLines") (EVar "src"))) (ELam ((PVar "before")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "declarationLines") (EVar "whole"))) (ELam ((PVar "after")) (ELet false (PVar "rows") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "src")) (ELet false (PVar "wholeRows") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "whole")) (ELet false (PVar "eol") (EIf (EApp (EApp (EVar "contains") (ELit (LString "\r\n"))) (EVar "src")) (ELit (LString "\r")) (ELit (LString ""))) (ELet false (PVar "taken") (ELam ((PTuple (PVar "from") (PVar "to"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "row"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "eol"))) (ELit (LString ""))))) (EApp (EApp (EVar "take") (EBinOp "+" (EBinOp "-" (EVar "to") (EVar "from")) (ELit (LInt 1)))) (EApp (EApp (EVar "drop") (EBinOp "-" (EVar "from") (ELit (LInt 1)))) (EVar "wholeRows"))))) (ELet false (PVar "go") (ELam ((PVar "line")) (ELam ((PVar "pairs")) (ELam ((PVar "left")) (EMatch (EVar "pairs") (arm (PList) () (EVar "left")) (arm (PCons (PTuple (PTuple (PVar "from") (PVar "to")) (PVar "new")) (PVar "rest")) () (EBlock (DoLet false false (PTuple (PVar "kept") (PVar "more")) (ETuple (EApp (EApp (EVar "take") (EBinOp "-" (EVar "from") (EVar "line"))) (EVar "left")) (EApp (EApp (EVar "drop") (EBinOp "-" (EBinOp "+" (EVar "to") (ELit (LInt 1))) (EVar "line"))) (EVar "left")))) (DoLet false false (PVar "own") (EIf (EBinOp "&&" (EBinOp "<=" (EVar "from") (EVar "last'")) (EBinOp ">=" (EVar "to") (EVar "first"))) (EApp (EVar "taken") (EVar "new")) (EApp (EApp (EVar "take") (EBinOp "-" (EBinOp "+" (EVar "to") (ELit (LInt 1))) (EVar "from"))) (EApp (EApp (EVar "drop") (EBinOp "-" (EVar "from") (EVar "line"))) (EVar "left"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "kept") (EVar "own")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "to") (ELit (LInt 1)))) (EVar "rest")) (EVar "more")))))))))) (ELet false (PVar "out") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 1))) (EApp (EApp (EVar "zip") (EVar "before")) (EVar "after"))) (EVar "rows"))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "length") (EVar "before")) (EApp (EMethodRef "length") (EVar "after"))) (EBinOp "==" (EApp (EVar "formatted") (EVar "out")) (EApp (EVar "Some") (EVar "whole")))) (EApp (EVar "Some") (EApp (EApp (EVar "lineEdits") (EVar "src")) (EVar "out"))) (EVar "None"))))))))))))))))
(DTypeSig false "formatted" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "formatted" ((PVar "src")) (EMatch (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (arm (PTuple (PVar "tokens") (PVar "offsets")) () (EApp (EVar "toOption") (EApp (EApp (EApp (EVar "formatSourceChecked") (EVar "src")) (EVar "tokens")) (EVar "offsets"))))))
(DTypeSig false "declarationLines" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "declarationLines" ((PVar "src")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "parseWithPositionsOpt") (EVar "src"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "positions")) () (ELet false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src")) (ELet false (PVar "end") (EApp (EApp (EApp (EVar "lastLineOf") (EVar "src")) (EVar "tokens")) (EVar "offsets")) (EApp (EVar "Some") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "declPosLine") (EVar "p")) (EApp (EVar "end") (EApp (EVar "declPosEndLine") (EVar "p")))))) (EApp (EVar "positionsDecls") (EVar "positions")))))))))))
