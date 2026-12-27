# META
source_lines=141
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/doctest_code.mdk — a file's doctests as code at the place the file has
-- it.  An example's expression runs in its module's scope, so a name in it is a use of
-- what that name means there: a rename that passes it over leaves a test that fails.
-- The symbol index (`tools/refindex.mdk`) walks these sources, and the token account
-- (`tools/token_account.mdk`) is given their identifiers.

import frontend.lexer.{collectComments}
import frontend.ast.{Loc(..)}
import list.{drop, sortOn, takeWhile, zip}
import string.{
  chars, contains, fromChars, indexOf, join, lines, repeat, split, trimAscii
}
import tools.doctest.{Example, exampleInput, exampleLine, extractExamples}
import tools.name_places.{NamePlace, placedIdentifiers}
import tools.source_tokens.{Tok(..), identifierTokens, recordHeads}

-- The function an example's expression is parsed as the body of.
export
doctestHost : String
doctestHost = "doctestHost"

{- | One source for each example of [src]: empty lines down to the example, the head
   `doctestHost () =` on the line above it, then the example's lines, their text at the
   columns the file has it.  A parse of one places every name where the file does.

   Left out: an example on the first line of a file, which has no line above it, and
   one whose lines are not where its comment's line number says. -}
export
doctestSources : String -> List String
doctestSources src =
  if not (contains "-- > " src || contains "  > " src) then
    []
  else
    let fileLines = arrayFromList (lines src)
    filterMap (sourceOf fileLines) (extractExamples (collectComments src))

sourceOf : Array String -> Example -> Option String
sourceOf fileLines example =
  let first = exampleLine example
  let bodies = split "\n" (exampleInput example)
  let placed =
    filterMap
      ((i, body) =>
        let at = first - 1 + i
        if at >= 0 && at < arrayLength fileLines then
          placedLine (arrayGetUnsafe at fileLines) body
        else
          None)
      (zip [0..length bodies] bodies)
  if first < 2 || length placed /= length bodies then
    None
  else
    Some "\{repeat (first - 2) "\n"}\{doctestHost} () =\n\{join "\n" placed}\n"

-- The text of an example's line [body] at the column [fileLine] has it: after the `> `
-- of a line that holds nothing before it but a comment's `--`.
placedLine : String -> String -> Option String
placedLine fileLine body =
  let all = chars fileLine
  let before = takeWhile (/= '>') all
  match drop (length before) all
    '>' :: ' ' :: after =>
      let lead = trimAscii (fromChars before)
      let text = fromChars after
      if (lead == "" || lead == "--") && trimAscii text == trimAscii body then
        Some "\{repeat (length before + 2) " "}\{text}"
      else
        None
    _ => None

{- | The identifiers of the examples [sources], which `doctestSources` gave, at the
   places the file has them, in source order. -}
export
doctestTokens : List String -> List Tok
doctestTokens sources =
  flatMap
    (source =>
      let (above, text) = belowBlank source
      identifierTokens text
        |> filter (t => t.tkText /= doctestHost)
        |> map (lowerTok above))
    sources

-- A source of `doctestSources` without the empty lines above its head, and how many
-- they are.  Reading them for each example costs the examples times the lines.
export
belowBlank : String -> (Int, String)
belowBlank source =
  let above = optionOr 0 (indexOf doctestHost source)
  (above, stringSlice above (stringLength source) source)

-- A token [above] lines further down.
export
lowerTok : Int -> Tok -> Tok
lowerTok above t = Tok { t | tkLoc = lowerLoc above t.tkLoc }

lowerLoc : Int -> Loc -> Loc
lowerLoc above (Loc file line col endLine endCol) =
  Loc file (line + above) col (endLine + above) endCol

{- | The identifiers of [src] that are code, in source order: its tokens, and those of
   its doctests. -}
export
codeTokens : String -> List Tok
codeTokens src =
  withDoctests (doctestTokens (doctestSources src)) (identifierTokens src)

{- | `placedIdentifiers` of [src] and of its doctests. -}
export
placedCode : String -> List (Tok, NamePlace)
placedCode src =
  placedIdentifiers src
    ++ flatMap
      (source =>
        let (above, text) = belowBlank source
        placedIdentifiers text
          |> filter ((t, _) => t.tkText /= doctestHost)
          |> map ((t, place) => (lowerTok above t, place)))
      (doctestSources src)

{- | `recordHeads` of [src] and of its doctests. -}
export
codeRecordHeads : String -> List (Loc, Loc)
codeRecordHeads src =
  let headsIn source =
    let (above, text) = belowBlank source
    map
      ((label, head) => (lowerLoc above label, lowerLoc above head))
      (recordHeads text)
  recordHeads src ++ flatMap headsIn (doctestSources src)

{- | The identifier tokens [tokens] of a source with those of its doctests, [examples],
   among them. -}
export
withDoctests : List Tok -> List Tok -> List Tok
withDoctests [] tokens = tokens
withDoctests examples tokens =
  sortOn
    (t => match t.tkLoc
      Loc _ line col _ _ => (line, col))
    (tokens ++ examples)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "collectComments" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "sortOn" false) (mem "takeWhile" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "contains" false) (mem "fromChars" false) (mem "indexOf" false) (mem "join" false) (mem "lines" false) (mem "repeat" false) (mem "split" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "exampleInput" false) (mem "exampleLine" false) (mem "extractExamples" false))))
(DUse false (UseGroup ("tools" "name_places") ((mem "NamePlace" false) (mem "placedIdentifiers" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" true) (mem "identifierTokens" false) (mem "recordHeads" false))))
(DTypeSig true "doctestHost" (TyCon "String"))
(DFunDef false "doctestHost" () (ELit (LString "doctestHost")))
(DTypeSig true "doctestSources" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doctestSources" ((PVar "src")) (EIf (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "-- > "))) (EVar "src")) (EApp (EApp (EVar "contains") (ELit (LString "  > "))) (EVar "src")))) (EListLit) (EBlock (DoLet false false (PVar "fileLines") (EApp (EVar "arrayFromList") (EApp (EVar "lines") (EVar "src")))) (DoExpr (EApp (EApp (EVar "filterMap") (EApp (EVar "sourceOf") (EVar "fileLines"))) (EApp (EVar "extractExamples") (EApp (EVar "collectComments") (EVar "src"))))))))
(DTypeSig false "sourceOf" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Example") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "sourceOf" ((PVar "fileLines") (PVar "example")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "exampleLine") (EVar "example"))) (DoLet false false (PVar "bodies") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "exampleInput") (EVar "example")))) (DoLet false false (PVar "placed") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "i") (PVar "body"))) (EBlock (DoLet false false (PVar "at") (EBinOp "+" (EBinOp "-" (EVar "first") (ELit (LInt 1))) (EVar "i"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "at") (ELit (LInt 0))) (EBinOp "<" (EVar "at") (EApp (EVar "arrayLength") (EVar "fileLines")))) (EApp (EApp (EVar "placedLine") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EVar "fileLines"))) (EVar "body")) (EVar "None")))))) (EApp (EApp (EVar "zip") (ERangeList (ELit (LInt 0)) (EApp (EVar "length") (EVar "bodies")) false)) (EVar "bodies")))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "first") (ELit (LInt 2))) (EBinOp "/=" (EApp (EVar "length") (EVar "placed")) (EApp (EVar "length") (EVar "bodies")))) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "repeat") (EBinOp "-" (EVar "first") (ELit (LInt 2)))) (ELit (LString "\n"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "doctestHost"))) (ELit (LString " () =\n"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "placed")))) (ELit (LString "\n"))))))))
(DTypeSig false "placedLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "placedLine" ((PVar "fileLine") (PVar "body")) (EBlock (DoLet false false (PVar "all") (EApp (EVar "chars") (EVar "fileLine"))) (DoLet false false (PVar "before") (EApp (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LChar ">"))))) (EVar "all"))) (DoExpr (EMatch (EApp (EApp (EVar "drop") (EApp (EVar "length") (EVar "before"))) (EVar "all")) (arm (PCons (PLit (LChar ">")) (PCons (PLit (LChar " ")) (PVar "after"))) () (EBlock (DoLet false false (PVar "lead") (EApp (EVar "trimAscii") (EApp (EVar "fromChars") (EVar "before")))) (DoLet false false (PVar "text") (EApp (EVar "fromChars") (EVar "after"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "lead") (ELit (LString ""))) (EBinOp "==" (EVar "lead") (ELit (LString "--")))) (EBinOp "==" (EApp (EVar "trimAscii") (EVar "text")) (EApp (EVar "trimAscii") (EVar "body")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "repeat") (EBinOp "+" (EApp (EVar "length") (EVar "before")) (ELit (LInt 2)))) (ELit (LString " "))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (EVar "None"))))) (arm PWild () (EVar "None"))))))
(DTypeSig true "doctestTokens" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Tok"))))
(DFunDef false "doctestTokens" ((PVar "sources")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "source")) (EBlock (DoLet false false (PTuple (PVar "above") (PVar "text")) (EApp (EVar "belowBlank") (EVar "source"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EVar "identifierTokens") (EVar "text")) (EApp (EVar "filter") (ELam ((PVar "t")) (EBinOp "/=" (EFieldAccess (EVar "t") "tkText") (EVar "doctestHost"))))) (EApp (EVar "map") (EApp (EVar "lowerTok") (EVar "above")))))))) (EVar "sources")))
(DTypeSig true "belowBlank" (TyFun (TyCon "String") (TyTuple (TyCon "Int") (TyCon "String"))))
(DFunDef false "belowBlank" ((PVar "source")) (EBlock (DoLet false false (PVar "above") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "indexOf") (EVar "doctestHost")) (EVar "source")))) (DoExpr (ETuple (EVar "above") (EApp (EApp (EApp (EVar "stringSlice") (EVar "above")) (EApp (EVar "stringLength") (EVar "source"))) (EVar "source"))))))
(DTypeSig true "lowerTok" (TyFun (TyCon "Int") (TyFun (TyCon "Tok") (TyCon "Tok"))))
(DFunDef false "lowerTok" ((PVar "above") (PVar "t")) (EVariantUpdate "Tok" (EVar "t") ((fa "tkLoc" (EApp (EApp (EVar "lowerLoc") (EVar "above")) (EFieldAccess (EVar "t") "tkLoc"))))))
(DTypeSig false "lowerLoc" (TyFun (TyCon "Int") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "lowerLoc" ((PVar "above") (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EBinOp "+" (EVar "line") (EVar "above"))) (EVar "col")) (EBinOp "+" (EVar "endLine") (EVar "above"))) (EVar "endCol")))
(DTypeSig true "codeTokens" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Tok"))))
(DFunDef false "codeTokens" ((PVar "src")) (EApp (EApp (EVar "withDoctests") (EApp (EVar "doctestTokens") (EApp (EVar "doctestSources") (EVar "src")))) (EApp (EVar "identifierTokens") (EVar "src"))))
(DTypeSig true "placedCode" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Tok") (TyCon "NamePlace")))))
(DFunDef false "placedCode" ((PVar "src")) (EBinOp "++" (EApp (EVar "placedIdentifiers") (EVar "src")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "source")) (EBlock (DoLet false false (PTuple (PVar "above") (PVar "text")) (EApp (EVar "belowBlank") (EVar "source"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EVar "placedIdentifiers") (EVar "text")) (EApp (EVar "filter") (ELam ((PTuple (PVar "t") PWild)) (EBinOp "/=" (EFieldAccess (EVar "t") "tkText") (EVar "doctestHost"))))) (EApp (EVar "map") (ELam ((PTuple (PVar "t") (PVar "place"))) (ETuple (EApp (EApp (EVar "lowerTok") (EVar "above")) (EVar "t")) (EVar "place"))))))))) (EApp (EVar "doctestSources") (EVar "src")))))
(DTypeSig true "codeRecordHeads" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "Loc")))))
(DFunDef false "codeRecordHeads" ((PVar "src")) (EBlock (DoLet false true (PVar "headsIn") (ELam ((PVar "source")) (EBlock (DoLet false false (PTuple (PVar "above") (PVar "text")) (EApp (EVar "belowBlank") (EVar "source"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "label") (PVar "head"))) (ETuple (EApp (EApp (EVar "lowerLoc") (EVar "above")) (EVar "label")) (EApp (EApp (EVar "lowerLoc") (EVar "above")) (EVar "head"))))) (EApp (EVar "recordHeads") (EVar "text"))))))) (DoExpr (EBinOp "++" (EApp (EVar "recordHeads") (EVar "src")) (EApp (EApp (EVar "flatMap") (EVar "headsIn")) (EApp (EVar "doctestSources") (EVar "src")))))))
(DTypeSig true "withDoctests" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyApp (TyCon "List") (TyCon "Tok")))))
(DFunDef false "withDoctests" ((PList) (PVar "tokens")) (EVar "tokens"))
(DFunDef false "withDoctests" ((PVar "examples") (PVar "tokens")) (EApp (EApp (EVar "sortOn") (ELam ((PVar "t")) (EMatch (EFieldAccess (EVar "t") "tkLoc") (arm (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) () (ETuple (EVar "line") (EVar "col")))))) (EBinOp "++" (EVar "tokens") (EVar "examples"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "lexer") ((mem "collectComments" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" true))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "sortOn" false) (mem "takeWhile" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "contains" false) (mem "fromChars" false) (mem "indexOf" false) (mem "join" false) (mem "lines" false) (mem "repeat" false) (mem "split" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("tools" "doctest") ((mem "Example" false) (mem "exampleInput" false) (mem "exampleLine" false) (mem "extractExamples" false))))
(DUse false (UseGroup ("tools" "name_places") ((mem "NamePlace" false) (mem "placedIdentifiers" false))))
(DUse false (UseGroup ("tools" "source_tokens") ((mem "Tok" true) (mem "identifierTokens" false) (mem "recordHeads" false))))
(DTypeSig true "doctestHost" (TyCon "String"))
(DFunDef false "doctestHost" () (ELit (LString "doctestHost")))
(DTypeSig true "doctestSources" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "doctestSources" ((PVar "src")) (EIf (EApp (EVar "not") (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString "-- > "))) (EVar "src")) (EApp (EApp (EVar "contains") (ELit (LString "  > "))) (EVar "src")))) (EListLit) (EBlock (DoLet false false (PVar "fileLines") (EApp (EVar "arrayFromList") (EApp (EVar "lines") (EVar "src")))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "sourceOf") (EVar "fileLines"))) (EApp (EVar "extractExamples") (EApp (EVar "collectComments") (EVar "src"))))))))
(DTypeSig false "sourceOf" (TyFun (TyApp (TyCon "Array") (TyCon "String")) (TyFun (TyCon "Example") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "sourceOf" ((PVar "fileLines") (PVar "example")) (EBlock (DoLet false false (PVar "first") (EApp (EVar "exampleLine") (EVar "example"))) (DoLet false false (PVar "bodies") (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "exampleInput") (EVar "example")))) (DoLet false false (PVar "placed") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "i") (PVar "body"))) (EBlock (DoLet false false (PVar "at") (EBinOp "+" (EBinOp "-" (EVar "first") (ELit (LInt 1))) (EVar "i"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "at") (ELit (LInt 0))) (EBinOp "<" (EVar "at") (EApp (EVar "arrayLength") (EVar "fileLines")))) (EApp (EApp (EVar "placedLine") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "at")) (EVar "fileLines"))) (EVar "body")) (EVar "None")))))) (EApp (EApp (EVar "zip") (ERangeList (ELit (LInt 0)) (EApp (EMethodRef "length") (EVar "bodies")) false)) (EVar "bodies")))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "first") (ELit (LInt 2))) (EBinOp "/=" (EApp (EMethodRef "length") (EVar "placed")) (EApp (EMethodRef "length") (EVar "bodies")))) (EVar "None") (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "repeat") (EBinOp "-" (EVar "first") (ELit (LInt 2)))) (ELit (LString "\n"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "doctestHost"))) (ELit (LString " () =\n"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EVar "placed")))) (ELit (LString "\n"))))))))
(DTypeSig false "placedLine" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "placedLine" ((PVar "fileLine") (PVar "body")) (EBlock (DoLet false false (PVar "all") (EApp (EVar "chars") (EVar "fileLine"))) (DoLet false false (PVar "before") (EApp (EApp (EVar "takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LChar ">"))))) (EDictApp "all"))) (DoExpr (EMatch (EApp (EApp (EVar "drop") (EApp (EMethodRef "length") (EVar "before"))) (EDictApp "all")) (arm (PCons (PLit (LChar ">")) (PCons (PLit (LChar " ")) (PVar "after"))) () (EBlock (DoLet false false (PVar "lead") (EApp (EVar "trimAscii") (EApp (EVar "fromChars") (EVar "before")))) (DoLet false false (PVar "text") (EApp (EVar "fromChars") (EVar "after"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "||" (EBinOp "==" (EVar "lead") (ELit (LString ""))) (EBinOp "==" (EVar "lead") (ELit (LString "--")))) (EBinOp "==" (EApp (EVar "trimAscii") (EVar "text")) (EApp (EVar "trimAscii") (EVar "body")))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "repeat") (EBinOp "+" (EApp (EMethodRef "length") (EVar "before")) (ELit (LInt 2)))) (ELit (LString " "))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString "")))) (EVar "None"))))) (arm PWild () (EVar "None"))))))
(DTypeSig true "doctestTokens" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Tok"))))
(DFunDef false "doctestTokens" ((PVar "sources")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "source")) (EBlock (DoLet false false (PTuple (PVar "above") (PVar "text")) (EApp (EVar "belowBlank") (EVar "source"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EVar "identifierTokens") (EVar "text")) (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EBinOp "/=" (EFieldAccess (EVar "t") "tkText") (EVar "doctestHost"))))) (EApp (EMethodRef "map") (EApp (EVar "lowerTok") (EVar "above")))))))) (EVar "sources")))
(DTypeSig true "belowBlank" (TyFun (TyCon "String") (TyTuple (TyCon "Int") (TyCon "String"))))
(DFunDef false "belowBlank" ((PVar "source")) (EBlock (DoLet false false (PVar "above") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "indexOf") (EVar "doctestHost")) (EVar "source")))) (DoExpr (ETuple (EVar "above") (EApp (EApp (EApp (EVar "stringSlice") (EVar "above")) (EApp (EVar "stringLength") (EVar "source"))) (EVar "source"))))))
(DTypeSig true "lowerTok" (TyFun (TyCon "Int") (TyFun (TyCon "Tok") (TyCon "Tok"))))
(DFunDef false "lowerTok" ((PVar "above") (PVar "t")) (EVariantUpdate "Tok" (EVar "t") ((fa "tkLoc" (EApp (EApp (EVar "lowerLoc") (EVar "above")) (EFieldAccess (EVar "t") "tkLoc"))))))
(DTypeSig false "lowerLoc" (TyFun (TyCon "Int") (TyFun (TyCon "Loc") (TyCon "Loc"))))
(DFunDef false "lowerLoc" ((PVar "above") (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") (PVar "endLine") (PVar "endCol"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "file")) (EBinOp "+" (EVar "line") (EVar "above"))) (EVar "col")) (EBinOp "+" (EVar "endLine") (EVar "above"))) (EVar "endCol")))
(DTypeSig true "codeTokens" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Tok"))))
(DFunDef false "codeTokens" ((PVar "src")) (EApp (EApp (EVar "withDoctests") (EApp (EVar "doctestTokens") (EApp (EVar "doctestSources") (EVar "src")))) (EApp (EVar "identifierTokens") (EVar "src"))))
(DTypeSig true "placedCode" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Tok") (TyCon "NamePlace")))))
(DFunDef false "placedCode" ((PVar "src")) (EBinOp "++" (EApp (EVar "placedIdentifiers") (EVar "src")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "source")) (EBlock (DoLet false false (PTuple (PVar "above") (PVar "text")) (EApp (EVar "belowBlank") (EVar "source"))) (DoExpr (EBinOp "|>" (EBinOp "|>" (EApp (EVar "placedIdentifiers") (EVar "text")) (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "t") PWild)) (EBinOp "/=" (EFieldAccess (EVar "t") "tkText") (EVar "doctestHost"))))) (EApp (EMethodRef "map") (ELam ((PTuple (PVar "t") (PVar "place"))) (ETuple (EApp (EApp (EVar "lowerTok") (EVar "above")) (EVar "t")) (EVar "place"))))))))) (EApp (EVar "doctestSources") (EVar "src")))))
(DTypeSig true "codeRecordHeads" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Loc") (TyCon "Loc")))))
(DFunDef false "codeRecordHeads" ((PVar "src")) (EBlock (DoLet false true (PVar "headsIn") (ELam ((PVar "source")) (EBlock (DoLet false false (PTuple (PVar "above") (PVar "text")) (EApp (EVar "belowBlank") (EVar "source"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "label") (PVar "head"))) (ETuple (EApp (EApp (EVar "lowerLoc") (EVar "above")) (EVar "label")) (EApp (EApp (EVar "lowerLoc") (EVar "above")) (EVar "head"))))) (EApp (EVar "recordHeads") (EVar "text"))))))) (DoExpr (EBinOp "++" (EApp (EVar "recordHeads") (EVar "src")) (EApp (EApp (EDictApp "flatMap") (EVar "headsIn")) (EApp (EVar "doctestSources") (EVar "src")))))))
(DTypeSig true "withDoctests" (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyFun (TyApp (TyCon "List") (TyCon "Tok")) (TyApp (TyCon "List") (TyCon "Tok")))))
(DFunDef false "withDoctests" ((PList) (PVar "tokens")) (EVar "tokens"))
(DFunDef false "withDoctests" ((PVar "examples") (PVar "tokens")) (EApp (EApp (EVar "sortOn") (ELam ((PVar "t")) (EMatch (EFieldAccess (EVar "t") "tkLoc") (arm (PCon "Loc" PWild (PVar "line") (PVar "col") PWild PWild) () (ETuple (EVar "line") (EVar "col")))))) (EBinOp "++" (EVar "tokens") (EVar "examples"))))
