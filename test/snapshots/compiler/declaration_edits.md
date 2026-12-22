# META
source_lines=146
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/declaration_edits.mdk — an edit of a file said by the declaration it
-- is about: replace it, put text after it, or remove it.
--
-- A declaration is whole lines: a signature with its clauses, or a `data`, `interface`
-- or other declaration.  The comment above it stays when it is replaced and goes when it
-- is removed, since it would otherwise be read as the next declaration's.

import frontend.lexer.{Comment, collectComments, commentLine, commentText}
import list.{sort}
import support.ordmap.{OrdMap, omEmpty, omHasKey, omInsert}
import string.{
  contains, lines as textLines, replaceAll, startsWith, trim, trimRight
}
import support.source_index.{SourceIndex, indexSource, sourcePositionToOffset}
import tools.agent_symbols.{
  Site(..), Snapshot, Symbol(..), SymbolKind(..), kindName, sourceText
}
import tools.source_tokens.{tokenLines}
import tools.text_edits.{FileEdit, editFile}

public export data Action = Replace | InsertAfter | Remove deriving (Eq)

-- The edit of [action] on the declaration of [s] with the new source [text], or why it
-- cannot be made.
export
declarationEdit : Snapshot ->
  Symbol ->
  Action ->
  String ->
  Result String FileEdit
declarationEdit snap s action text =
  let (Site path _) = s.sySite
  match (s.syOwner, sort s.syRows, sourceText snap path)
    _ if s.syLibrary =>
      Err "`\{s.syName}` is declared outside the project, in `\{s.syModule}`"
    (Some owner, _, _) =>
      Err
        "`\{s.syName}` is a \{kindName s.syKind} of `\{owner}`; edit the declaration of `\{owner}`"
    (_, (first, firstEnd) :: rest, Some source) =>
      let end = fold (top row => max top (snd row)) firstEnd rest
      let opening = trim (rowAt (arrayFromList (textLines source)) first)
      let dropsAttribute =
        action == Replace
          && startsWith "@" opening
          && not (startsWith "@" (trim text))
      if any (gapHolds source) (gaps firstEnd rest) then
        Err
          "the clauses of `\{s.syName}` have other declarations between them; edit by range"
      else if dropsAttribute then
        Err
          "the declaration of `\{s.syName}` starts with an attribute, `\{opening}`; begin 'text' with it, or edit by range to take it away"
      else
        edited path source first end action (trimRight text)
    _ => Err "the declaration of `\{s.syName}` is not known"

-- The lines strictly between one part of a declaration and the next.
gaps : Int -> List (Int, Int) -> List (Int, Int)
gaps _ [] = []
gaps end ((first, next) :: rest) = (end + 1, first - 1) :: gaps next rest

gapHolds : String -> (Int, Int) -> Bool
gapHolds source (from, to) =
  from <= to && any (line => from <= line && line <= to) (tokenLines source)

edited : String ->
  String ->
  Int ->
  Int ->
  Action ->
  String ->
  Result String FileEdit
edited path source first end action text =
  let index = indexSource source
  let rows = arrayFromList (textLines source)
  let from = lineStart index source first
  let to = lineStart index source end + lengthAt rows end
  let written = asLinesOf source
  let part = match action
    Replace => (from, to, written text)
    InsertAfter => (to, to, written "\n\n\{text}")
    Remove =>
      let top = commentAbove (ownCommentLines rows source) first
      (
        lineStart index source top,
        lineStart index source (afterBlank rows end),
        "",
      )
  mapErr
    (_ => "the declaration has no place in '\{path}'")
    (editFile path source [part])

-- [text] with the line ends of [source].
asLinesOf : String -> String -> String
asLinesOf source text =
  if contains "\r\n" source then
    replaceAll "\n" "\r\n" (replaceAll "\r\n" "\n" text)
  else
    text

-- The offset of a 1-based line, or the end of the text past its last one.
lineStart : SourceIndex -> String -> Int -> Int
lineStart index source line =
  optionOrElse (_ => stringLength source) (sourcePositionToOffset index line 0)

lengthAt : Array String -> Int -> Int
lengthAt rows line = stringLength (rowAt rows line)

rowAt : Array String -> Int -> String
rowAt rows line =
  if 1 <= line && line <= arrayLength rows then
    arrayGetUnsafe (line - 1) rows
  else
    ""

-- The first line past [end] that is not blank.
afterBlank : Array String -> Int -> Int
afterBlank rows end = go (end + 1)
  where
    go line
      | line <= arrayLength rows && trim (rowAt rows line) == "" = go (line + 1)
      | otherwise = line

-- The first line of the comment that touches line [first] from above.
commentAbove : OrdMap Unit -> Int -> Int
commentAbove held first =
  if omHasKey (intToString (first - 1)) held then
    commentAbove held (first - 1)
  else
    first

-- The lines that hold a comment and nothing else.
ownCommentLines : Array String -> String -> OrdMap Unit
ownCommentLines rows source =
  fold (addComment rows) omEmpty (collectComments source)

addComment : Array String -> OrdMap Unit -> Comment -> OrdMap Unit
addComment rows held c =
  let first = commentLine c
  let opening = trim (rowAt rows first)
  if startsWith "--" opening || startsWith "{-" opening then
    fold
      (acc n => omInsert (intToString (first + n)) () acc)
      held
      [0..length (textLines (commentText c))]
  else
    held
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "collectComments" false) (mem "commentLine" false) (mem "commentText" false))))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "lines" false "textLines") (mem "replaceAll" false) (mem "startsWith" false) (mem "trim" false) (mem "trimRight" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Site" true) (mem "Snapshot" false) (mem "Symbol" true) (mem "SymbolKind" true) (mem "kindName" false) (mem "sourceText" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "tokenLines" false))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "FileEdit" false) (mem "editFile" false))))
(DData Public "Action" () ((variant "Replace" (ConPos)) (variant "InsertAfter" (ConPos)) (variant "Remove" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Action")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Replace") (PCon "Replace")) () (EVar "True")) (arm (PTuple (PCon "InsertAfter") (PCon "InsertAfter")) () (EVar "True")) (arm (PTuple (PCon "Remove") (PCon "Remove")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "declarationEdit" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyFun (TyCon "Action") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "FileEdit")))))))
(DFunDef false "declarationEdit" ((PVar "snap") (PVar "s") (PVar "action") (PVar "text")) (EBlock (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite")) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "s") "syOwner") (EApp (EVar "sort") (EFieldAccess (EVar "s") "syRows")) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path"))) (arm PWild ((GBool (EFieldAccess (EVar "s") "syLibrary"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` is declared outside the project, in `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString "`"))))) (arm (PTuple (PCon "Some" (PVar "owner")) PWild PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` is a "))) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EFieldAccess (EVar "s") "syKind")))) (ELit (LString " of `"))) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "`; edit the declaration of `"))) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "`"))))) (arm (PTuple PWild (PCons (PTuple (PVar "first") (PVar "firstEnd")) (PVar "rest")) (PCon "Some" (PVar "source"))) () (EBlock (DoLet false false (PVar "end") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "top") (PVar "row")) (EApp (EApp (EVar "max") (EVar "top")) (EApp (EVar "snd") (EVar "row"))))) (EVar "firstEnd")) (EVar "rest"))) (DoLet false false (PVar "opening") (EApp (EVar "trim") (EApp (EApp (EVar "rowAt") (EApp (EVar "arrayFromList") (EApp (EVar "textLines") (EVar "source")))) (EVar "first")))) (DoLet false false (PVar "dropsAttribute") (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "action") (EVar "Replace")) (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EVar "opening"))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EApp (EVar "trim") (EVar "text")))))) (DoExpr (EIf (EApp (EApp (EVar "any") (EApp (EVar "gapHolds") (EVar "source"))) (EApp (EApp (EVar "gaps") (EVar "firstEnd")) (EVar "rest"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the clauses of `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` have other declarations between them; edit by range")))) (EIf (EVar "dropsAttribute") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the declaration of `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` starts with an attribute, `"))) (EApp (EVar "$core.display") (EVar "opening"))) (ELit (LString "`; begin 'text' with it, or edit by range to take it away")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "edited") (EVar "path")) (EVar "source")) (EVar "first")) (EVar "end")) (EVar "action")) (EApp (EVar "trimRight") (EVar "text")))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the declaration of `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` is not known")))))))))
(DTypeSig false "gaps" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "gaps" (PWild (PList)) (EListLit))
(DFunDef false "gaps" ((PVar "end") (PCons (PTuple (PVar "first") (PVar "next")) (PVar "rest"))) (EBinOp "::" (ETuple (EBinOp "+" (EVar "end") (ELit (LInt 1))) (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EApp (EApp (EVar "gaps") (EVar "next")) (EVar "rest"))))
(DTypeSig false "gapHolds" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "gapHolds" ((PVar "source") (PTuple (PVar "from") (PVar "to"))) (EBinOp "&&" (EBinOp "<=" (EVar "from") (EVar "to")) (EApp (EApp (EVar "any") (ELam ((PVar "line")) (EBinOp "&&" (EBinOp "<=" (EVar "from") (EVar "line")) (EBinOp "<=" (EVar "line") (EVar "to"))))) (EApp (EVar "tokenLines") (EVar "source")))))
(DTypeSig false "edited" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Action") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "FileEdit")))))))))
(DFunDef false "edited" ((PVar "path") (PVar "source") (PVar "first") (PVar "end") (PVar "action") (PVar "text")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "source"))) (DoLet false false (PVar "rows") (EApp (EVar "arrayFromList") (EApp (EVar "textLines") (EVar "source")))) (DoLet false false (PVar "from") (EApp (EApp (EApp (EVar "lineStart") (EVar "index")) (EVar "source")) (EVar "first"))) (DoLet false false (PVar "to") (EBinOp "+" (EApp (EApp (EApp (EVar "lineStart") (EVar "index")) (EVar "source")) (EVar "end")) (EApp (EApp (EVar "lengthAt") (EVar "rows")) (EVar "end")))) (DoLet false false (PVar "written") (EApp (EVar "asLinesOf") (EVar "source"))) (DoLet false false (PVar "part") (EMatch (EVar "action") (arm (PCon "Replace") () (ETuple (EVar "from") (EVar "to") (EApp (EVar "written") (EVar "text")))) (arm (PCon "InsertAfter") () (ETuple (EVar "to") (EVar "to") (EApp (EVar "written") (EBinOp "++" (EBinOp "++" (ELit (LString "\n\n")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))))) (arm (PCon "Remove") () (EBlock (DoLet false false (PVar "top") (EApp (EApp (EVar "commentAbove") (EApp (EApp (EVar "ownCommentLines") (EVar "rows")) (EVar "source"))) (EVar "first"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "lineStart") (EVar "index")) (EVar "source")) (EVar "top")) (EApp (EApp (EApp (EVar "lineStart") (EVar "index")) (EVar "source")) (EApp (EApp (EVar "afterBlank") (EVar "rows")) (EVar "end"))) (ELit (LString "")))))))) (DoExpr (EApp (EApp (EVar "mapErr") (ELam (PWild) (EBinOp "++" (EBinOp "++" (ELit (LString "the declaration has no place in '")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "'"))))) (EApp (EApp (EApp (EVar "editFile") (EVar "path")) (EVar "source")) (EListLit (EVar "part")))))))
(DTypeSig false "asLinesOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "asLinesOf" ((PVar "source") (PVar "text")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "\r\n"))) (EVar "source")) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "\n"))) (ELit (LString "\r\n"))) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "\r\n"))) (ELit (LString "\n"))) (EVar "text"))) (EVar "text")))
(DTypeSig false "lineStart" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lineStart" ((PVar "index") (PVar "source") (PVar "line")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "stringLength") (EVar "source")))) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EVar "index")) (EVar "line")) (ELit (LInt 0)))))
(DTypeSig false "lengthAt" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lengthAt" ((PVar "rows") (PVar "line")) (EApp (EVar "stringLength") (EApp (EApp (EVar "rowAt") (EVar "rows")) (EVar "line"))))
(DTypeSig false "rowAt" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "rowAt" ((PVar "rows") (PVar "line")) (EIf (EBinOp "&&" (EBinOp "<=" (ELit (LInt 1)) (EVar "line")) (EBinOp "<=" (EVar "line") (EApp (EVar "arrayLength") (EVar "rows")))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "rows")) (ELit (LString ""))))
(DTypeSig false "afterBlank" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "afterBlank" ((PVar "rows") (PVar "end")) (ELetGroup ((lgb "go" (clause ((PVar "line")) (EIf (EBinOp "&&" (EBinOp "<=" (EVar "line") (EApp (EVar "arrayLength") (EVar "rows"))) (EBinOp "==" (EApp (EVar "trim") (EApp (EApp (EVar "rowAt") (EVar "rows")) (EVar "line"))) (ELit (LString "")))) (EApp (EVar "go") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "line") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EBinOp "+" (EVar "end") (ELit (LInt 1))))))
(DTypeSig false "commentAbove" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "commentAbove" ((PVar "held") (PVar "first")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EBinOp "-" (EVar "first") (ELit (LInt 1))))) (EVar "held")) (EApp (EApp (EVar "commentAbove") (EVar "held")) (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EVar "first")))
(DTypeSig false "ownCommentLines" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "ownCommentLines" ((PVar "rows") (PVar "source")) (EApp (EApp (EApp (EVar "fold") (EApp (EVar "addComment") (EVar "rows"))) (EVar "omEmpty")) (EApp (EVar "collectComments") (EVar "source"))))
(DTypeSig false "addComment" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Comment") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "addComment" ((PVar "rows") (PVar "held") (PVar "c")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "commentLine") (EVar "c"))) (DoLet false false (PVar "opening") (EApp (EVar "trim") (EApp (EApp (EVar "rowAt") (EVar "rows")) (EVar "first")))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EVar "opening")) (EApp (EApp (EVar "startsWith") (ELit (LString "{-"))) (EVar "opening"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EBinOp "+" (EVar "first") (EVar "n")))) (ELit LUnit)) (EVar "acc")))) (EVar "held")) (ERangeList (ELit (LInt 0)) (EApp (EVar "length") (EApp (EVar "textLines") (EApp (EVar "commentText") (EVar "c")))) false)) (EVar "held")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Comment" false) (mem "collectComments" false) (mem "commentLine" false) (mem "commentText" false))))
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omHasKey" false) (mem "omInsert" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "lines" false "textLines") (mem "replaceAll" false) (mem "startsWith" false) (mem "trim" false) (mem "trimRight" false))))
(DUse false (UseGroup ("support" "source_index") ((mem "SourceIndex" false) (mem "indexSource" false) (mem "sourcePositionToOffset" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Site" true) (mem "Snapshot" false) (mem "Symbol" true) (mem "SymbolKind" true) (mem "kindName" false) (mem "sourceText" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "tokenLines" false))))
(DUse false (UseGroup ("tools" "text_edits") ((mem "FileEdit" false) (mem "editFile" false))))
(DData Public "Action" () ((variant "Replace" (ConPos)) (variant "InsertAfter" (ConPos)) (variant "Remove" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Action")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Replace") (PCon "Replace")) () (EVar "True")) (arm (PTuple (PCon "InsertAfter") (PCon "InsertAfter")) () (EVar "True")) (arm (PTuple (PCon "Remove") (PCon "Remove")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DTypeSig true "declarationEdit" (TyFun (TyCon "Snapshot") (TyFun (TyCon "Symbol") (TyFun (TyCon "Action") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "FileEdit")))))))
(DFunDef false "declarationEdit" ((PVar "snap") (PVar "s") (PVar "action") (PVar "text")) (EBlock (DoLet false false (PCon "Site" (PVar "path") PWild) (EFieldAccess (EVar "s") "sySite")) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "s") "syOwner") (EApp (EVar "sort") (EFieldAccess (EVar "s") "syRows")) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path"))) (arm PWild ((GBool (EFieldAccess (EVar "s") "syLibrary"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` is declared outside the project, in `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syModule"))) (ELit (LString "`"))))) (arm (PTuple (PCon "Some" (PVar "owner")) PWild PWild) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` is a "))) (EApp (EVar "$core.display") (EApp (EVar "kindName") (EFieldAccess (EVar "s") "syKind")))) (ELit (LString " of `"))) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "`; edit the declaration of `"))) (EApp (EVar "$core.display") (EVar "owner"))) (ELit (LString "`"))))) (arm (PTuple PWild (PCons (PTuple (PVar "first") (PVar "firstEnd")) (PVar "rest")) (PCon "Some" (PVar "source"))) () (EBlock (DoLet false false (PVar "end") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "top") (PVar "row")) (EApp (EApp (EMethodRef "max") (EVar "top")) (EApp (EVar "snd") (EVar "row"))))) (EVar "firstEnd")) (EVar "rest"))) (DoLet false false (PVar "opening") (EApp (EVar "trim") (EApp (EApp (EVar "rowAt") (EApp (EVar "arrayFromList") (EApp (EVar "textLines") (EVar "source")))) (EVar "first")))) (DoLet false false (PVar "dropsAttribute") (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "action") (EVar "Replace")) (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EVar "opening"))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "@"))) (EApp (EVar "trim") (EVar "text")))))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (EApp (EVar "gapHolds") (EVar "source"))) (EApp (EApp (EVar "gaps") (EVar "firstEnd")) (EVar "rest"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the clauses of `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` have other declarations between them; edit by range")))) (EIf (EVar "dropsAttribute") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the declaration of `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` starts with an attribute, `"))) (EApp (EVar "$core.display") (EVar "opening"))) (ELit (LString "`; begin 'text' with it, or edit by range to take it away")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "edited") (EVar "path")) (EVar "source")) (EVar "first")) (EVar "end")) (EVar "action")) (EApp (EVar "trimRight") (EVar "text")))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the declaration of `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "s") "syName"))) (ELit (LString "` is not known")))))))))
(DTypeSig false "gaps" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "gaps" (PWild (PList)) (EListLit))
(DFunDef false "gaps" ((PVar "end") (PCons (PTuple (PVar "first") (PVar "next")) (PVar "rest"))) (EBinOp "::" (ETuple (EBinOp "+" (EVar "end") (ELit (LInt 1))) (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EApp (EApp (EVar "gaps") (EVar "next")) (EVar "rest"))))
(DTypeSig false "gapHolds" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Bool"))))
(DFunDef false "gapHolds" ((PVar "source") (PTuple (PVar "from") (PVar "to"))) (EBinOp "&&" (EBinOp "<=" (EVar "from") (EVar "to")) (EApp (EApp (EDictApp "any") (ELam ((PVar "line")) (EBinOp "&&" (EBinOp "<=" (EVar "from") (EVar "line")) (EBinOp "<=" (EVar "line") (EVar "to"))))) (EApp (EVar "tokenLines") (EVar "source")))))
(DTypeSig false "edited" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Action") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "FileEdit")))))))))
(DFunDef false "edited" ((PVar "path") (PVar "source") (PVar "first") (PVar "end") (PVar "action") (PVar "text")) (EBlock (DoLet false false (PVar "index") (EApp (EVar "indexSource") (EVar "source"))) (DoLet false false (PVar "rows") (EApp (EVar "arrayFromList") (EApp (EVar "textLines") (EVar "source")))) (DoLet false false (PVar "from") (EApp (EApp (EApp (EVar "lineStart") (EMethodRef "index")) (EVar "source")) (EVar "first"))) (DoLet false false (PVar "to") (EBinOp "+" (EApp (EApp (EApp (EVar "lineStart") (EMethodRef "index")) (EVar "source")) (EVar "end")) (EApp (EApp (EVar "lengthAt") (EVar "rows")) (EVar "end")))) (DoLet false false (PVar "written") (EApp (EVar "asLinesOf") (EVar "source"))) (DoLet false false (PVar "part") (EMatch (EVar "action") (arm (PCon "Replace") () (ETuple (EVar "from") (EVar "to") (EApp (EVar "written") (EVar "text")))) (arm (PCon "InsertAfter") () (ETuple (EVar "to") (EVar "to") (EApp (EVar "written") (EBinOp "++" (EBinOp "++" (ELit (LString "\n\n")) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))))) (arm (PCon "Remove") () (EBlock (DoLet false false (PVar "top") (EApp (EApp (EVar "commentAbove") (EApp (EApp (EVar "ownCommentLines") (EVar "rows")) (EVar "source"))) (EVar "first"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "lineStart") (EMethodRef "index")) (EVar "source")) (EVar "top")) (EApp (EApp (EApp (EVar "lineStart") (EMethodRef "index")) (EVar "source")) (EApp (EApp (EVar "afterBlank") (EVar "rows")) (EVar "end"))) (ELit (LString "")))))))) (DoExpr (EApp (EApp (EVar "mapErr") (ELam (PWild) (EBinOp "++" (EBinOp "++" (ELit (LString "the declaration has no place in '")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "'"))))) (EApp (EApp (EApp (EVar "editFile") (EVar "path")) (EVar "source")) (EListLit (EVar "part")))))))
(DTypeSig false "asLinesOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "asLinesOf" ((PVar "source") (PVar "text")) (EIf (EApp (EApp (EVar "contains") (ELit (LString "\r\n"))) (EVar "source")) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "\n"))) (ELit (LString "\r\n"))) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "\r\n"))) (ELit (LString "\n"))) (EVar "text"))) (EVar "text")))
(DTypeSig false "lineStart" (TyFun (TyCon "SourceIndex") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "lineStart" ((PVar "index") (PVar "source") (PVar "line")) (EApp (EApp (EVar "optionOrElse") (ELam (PWild) (EApp (EVar "stringLength") (EVar "source")))) (EApp (EApp (EApp (EVar "sourcePositionToOffset") (EMethodRef "index")) (EVar "line")) (ELit (LInt 0)))))
(DTypeSig false "lengthAt" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lengthAt" ((PVar "rows") (PVar "line")) (EApp (EVar "stringLength") (EApp (EApp (EVar "rowAt") (EVar "rows")) (EVar "line"))))
(DTypeSig false "rowAt" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "rowAt" ((PVar "rows") (PVar "line")) (EIf (EBinOp "&&" (EBinOp "<=" (ELit (LInt 1)) (EVar "line")) (EBinOp "<=" (EVar "line") (EApp (EVar "arrayLength") (EVar "rows")))) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "rows")) (ELit (LString ""))))
(DTypeSig false "afterBlank" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "afterBlank" ((PVar "rows") (PVar "end")) (ELetGroup ((lgb "go" (clause ((PVar "line")) (EIf (EBinOp "&&" (EBinOp "<=" (EVar "line") (EApp (EVar "arrayLength") (EVar "rows"))) (EBinOp "==" (EApp (EVar "trim") (EApp (EApp (EVar "rowAt") (EVar "rows")) (EVar "line"))) (ELit (LString "")))) (EApp (EVar "go") (EBinOp "+" (EVar "line") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "line") (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EBinOp "+" (EVar "end") (ELit (LInt 1))))))
(DTypeSig false "commentAbove" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "commentAbove" ((PVar "held") (PVar "first")) (EIf (EApp (EApp (EVar "omHasKey") (EApp (EVar "intToString") (EBinOp "-" (EVar "first") (ELit (LInt 1))))) (EVar "held")) (EApp (EApp (EVar "commentAbove") (EVar "held")) (EBinOp "-" (EVar "first") (ELit (LInt 1)))) (EVar "first")))
(DTypeSig false "ownCommentLines" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "ownCommentLines" ((PVar "rows") (PVar "source")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EVar "addComment") (EVar "rows"))) (EVar "omEmpty")) (EApp (EVar "collectComments") (EVar "source"))))
(DTypeSig false "addComment" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "Comment") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "addComment" ((PVar "rows") (PVar "held") (PVar "c")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "commentLine") (EVar "c"))) (DoLet false false (PVar "opening") (EApp (EVar "trim") (EApp (EApp (EVar "rowAt") (EVar "rows")) (EVar "first")))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "--"))) (EVar "opening")) (EApp (EApp (EVar "startsWith") (ELit (LString "{-"))) (EVar "opening"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "intToString") (EBinOp "+" (EVar "first") (EVar "n")))) (ELit LUnit)) (EVar "acc")))) (EVar "held")) (ERangeList (ELit (LInt 0)) (EApp (EMethodRef "length") (EApp (EVar "textLines") (EApp (EVar "commentText") (EVar "c")))) false)) (EVar "held")))))
