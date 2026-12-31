# META
source_lines=142
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/printer.mdk — source text from the AST (compiler/frontend/ast.mdk): the
-- entry points that print an expression, a declaration or a program, for the REPL,
-- `medaka new`, `lint --fix` and hover.  They print no comment; `medaka fmt`
-- (tools/fmt.mdk) prints a declaration with its comments through `tools/printer_decl.mdk`.
--
-- AST notes:
--   * `ELoc` wrappers are transparent; the printer peels them for layout
--     decisions and reads them for source lines (comment placement, blank
--     lines).
--   * `EMethodRef` and `EDictApp` carry only a name and print as it.  The nodes of the
--     typed pipeline (`EVarAt`, `EMethodAt`, `EDictAt`) never come from the parser; they
--     print as what they wrap, which keeps the match total.

import frontend.ast.{Expr, Decl}
import frontend.lex_literal.{readCharacter, readByteLiteral}
import string as S
import support.char.{isIdentChar}
import support.util.{isEmptyL, dedup, lookupAssoc, reverseL}
import tools.printer_decl.{printDecl}
import tools.printer_doc.{render}
import tools.printer_expr.{printExpr, printDefRhs}
import tools.printer_precedence.{precTop}

export
exprToString : Expr -> String
exprToString e = render (printExpr precTop e)

-- `exprToString` for text the lexer reads again.  Desugar's generated binders
-- (`$sec$s`, `$do$x`, `$annot$0$`) are not source-spellable, so each distinct
-- one is renamed to a fresh `__pt<n>`; `fmt` and the lint messages keep
-- printing through `exprToString`, which leaves every name as it is.
export
exprToLexableString : Expr -> String
exprToLexableString e = spellGenerated (exprToString e)

-- The right-hand side of a top-level definition, ` = body` with its `where`
-- block, for text the lexer reads again.  The bindings of a `where` see each
-- other and may bind values, which nested `let rec … in` cannot say, so a body
-- that carries one is printed as a definition's, not as an expression.
export
defRhsToLexableString : Expr -> String
defRhsToLexableString e = spellGenerated (render (printDefRhs e))

spellGenerated : String -> String
spellGenerated text =
  let (pieces, rest) = generatedPieces text
  let names = dedup (map snd pieces)
  if isEmptyL names then
    text
  else
    let spelled = spellings (freshNamePrefix 0 text) 0 names
    stringConcat (map (spellPiece spelled) pieces) ++ rest

-- The prefix occurs nowhere in [text], so no spelling can capture a name that
-- is already there.
freshNamePrefix : Int -> String -> String
freshNamePrefix n text =
  let prefix = "__pt\{S.repeat n "x"}"
  if S.contains prefix text then freshNamePrefix (n + 1) text else prefix

spellings : String -> Int -> List String -> List (String, String)
spellings _ _ [] = []
spellings prefix i (g :: rest) =
  (g, "\{prefix}\{intToString i}") :: spellings prefix (i + 1) rest

spellPiece : List (String, String) -> (String, String) -> String
spellPiece spelled (before, g) = before ++ optionOr g (lookupAssoc g spelled)

-- Splits printed source into (verbatim text, the `$`-led name after it) pairs
-- and the text after the last name.  A `$` inside a string literal (an
-- interpolation is code again) or a char or byte literal is text.  The lexer
-- decides what a `'` opens: at a token start it opens a char literal, and a
-- `b` there opens `b'x'` when `readByteLiteral` reads one; after a name
-- character it is that name's prime.
generatedPieces : String -> (List (String, String), String)
generatedPieces text = scanCode 0 0 [] [] False
  where
    cs = stringToChars text
    n = arrayLength cs
    at i = arrayGetUnsafe i cs
    finish from pieces = (reverseL pieces, stringSlice from n text)
    -- `from` starts the pending verbatim text, `stack` holds the open `\{`
    -- brace depths, and `named` says the previous character continues a name.
    scanCode i from stack pieces named =
      if i >= n then
        finish from pieces
      else
        codeAt (at i) i from stack pieces named
    codeAt c i from stack pieces named
      | c == '"' = scanStr (i + 1) from stack pieces
      | c == '$' =
        let j = identEnd (i + 1)
        scanCode
          j
          j
          stack
          ((stringSlice from i text, stringSlice i j text) :: pieces)
          True
      | c == '\'' && not named = match readCharacter cs i
        Ok (_, next) => scanCode next from stack pieces False
        Err _ => scanCode (i + 1) from stack pieces False
      | c == 'b'
        && not named
        && i + 1 < n
        && at (i + 1) == '\'' = match readByteLiteral cs i
        Ok (_, next) => scanCode next from stack pieces False
        Err _ => scanCode (i + 1) from stack pieces True
      | c == '{' = scanCode (i + 1) from (openBrace stack) pieces False
      | c == '}' = match stack
        [] => scanCode (i + 1) from stack pieces False
        1 :: outer => scanStr (i + 1) from outer pieces
        d :: outer => scanCode (i + 1) from (d - 1 :: outer) pieces False
      | otherwise = scanCode (i + 1) from stack pieces (isIdentChar c)
    scanStr i from stack pieces =
      if i >= n then finish from pieces else strAt (at i) i from stack pieces
    strAt c i from stack pieces
      | c == '\\' && i + 1 < n && at (i + 1) == '{' =
        scanCode (i + 2) from (1 :: stack) pieces False
      | c == '\\' = scanStr (i + 2) from stack pieces
      | c == '"' = scanCode (i + 1) from stack pieces False
      | otherwise = scanStr (i + 1) from stack pieces
    identEnd j =
      if j < n && (isIdentChar (at j) || at j == '$') then
        identEnd (j + 1)
      else
        j

openBrace : List Int -> List Int
openBrace [] = []
openBrace (d :: outer) = d + 1 :: outer

export
declToString : Decl -> String
declToString d = render (printDecl d)

-- Each declaration on lines of its own.
export
programToString : List Decl -> String
programToString decls = stringConcat (map declLine decls)

declLine : Decl -> String
declLine d = render (printDecl d) ++ "\n"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Expr" false) (mem "Decl" false))))
(DUse false (UseGroup ("frontend" "lex_literal") ((mem "readCharacter" false) (mem "readByteLiteral" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false) (mem "dedup" false) (mem "lookupAssoc" false) (mem "reverseL" false))))
(DUse false (UseGroup ("tools" "printer_decl") ((mem "printDecl" false))))
(DUse false (UseGroup ("tools" "printer_doc") ((mem "render" false))))
(DUse false (UseGroup ("tools" "printer_expr") ((mem "printExpr" false) (mem "printDefRhs" false))))
(DUse false (UseGroup ("tools" "printer_precedence") ((mem "precTop" false))))
(DTypeSig true "exprToString" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "exprToString" ((PVar "e")) (EApp (EVar "render") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e"))))
(DTypeSig true "exprToLexableString" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "exprToLexableString" ((PVar "e")) (EApp (EVar "spellGenerated") (EApp (EVar "exprToString") (EVar "e"))))
(DTypeSig true "defRhsToLexableString" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "defRhsToLexableString" ((PVar "e")) (EApp (EVar "spellGenerated") (EApp (EVar "render") (EApp (EVar "printDefRhs") (EVar "e")))))
(DTypeSig false "spellGenerated" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "spellGenerated" ((PVar "text")) (EBlock (DoLet false false (PTuple (PVar "pieces") (PVar "rest")) (EApp (EVar "generatedPieces") (EVar "text"))) (DoLet false false (PVar "names") (EApp (EVar "dedup") (EApp (EApp (EVar "map") (EVar "snd")) (EVar "pieces")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "names")) (EVar "text") (EBlock (DoLet false false (PVar "spelled") (EApp (EApp (EApp (EVar "spellings") (EApp (EApp (EVar "freshNamePrefix") (ELit (LInt 0))) (EVar "text"))) (ELit (LInt 0))) (EVar "names"))) (DoExpr (EBinOp "++" (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EApp (EVar "spellPiece") (EVar "spelled"))) (EVar "pieces"))) (EVar "rest"))))))))
(DTypeSig false "freshNamePrefix" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "freshNamePrefix" ((PVar "n") (PVar "text")) (EBlock (DoLet false false (PVar "prefix") (EBinOp "++" (EBinOp "++" (ELit (LString "__pt")) (EApp (EVar "$core.display") (EApp (EApp (EVar "S.repeat") (EVar "n")) (ELit (LString "x"))))) (ELit (LString "")))) (DoExpr (EIf (EApp (EApp (EVar "S.contains") (EVar "prefix")) (EVar "text")) (EApp (EApp (EVar "freshNamePrefix") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "text")) (EVar "prefix")))))
(DTypeSig false "spellings" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "spellings" (PWild PWild (PList)) (EListLit))
(DFunDef false "spellings" ((PVar "prefix") (PVar "i") (PCons (PVar "g") (PVar "rest"))) (EBinOp "::" (ETuple (EVar "g") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (EApp (EApp (EApp (EVar "spellings") (EVar "prefix")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "spellPiece" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String"))))
(DFunDef false "spellPiece" ((PVar "spelled") (PTuple (PVar "before") (PVar "g"))) (EBinOp "++" (EVar "before") (EApp (EApp (EVar "optionOr") (EVar "g")) (EApp (EApp (EVar "lookupAssoc") (EVar "g")) (EVar "spelled")))))
(DTypeSig false "generatedPieces" (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "generatedPieces" ((PVar "text")) (ELetGroup ((lgb "cs" (clause () (EApp (EVar "stringToChars") (EVar "text")))) (lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "at" (clause ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (lgb "finish" (clause ((PVar "from") (PVar "pieces")) (ETuple (EApp (EVar "reverseL") (EVar "pieces")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "n")) (EVar "text"))))) (lgb "scanCode" (clause ((PVar "i") (PVar "from") (PVar "stack") (PVar "pieces") (PVar "named")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EApp (EVar "finish") (EVar "from")) (EVar "pieces")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "codeAt") (EApp (EVar "at") (EVar "i"))) (EVar "i")) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "named"))))) (lgb "codeAt" (clause ((PVar "c") (PVar "i") (PVar "from") (PVar "stack") (PVar "pieces") (PVar "named")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EApp (EApp (EVar "scanStr") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "$"))) (EBlock (DoLet false false (PVar "j") (EApp (EVar "identEnd") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EVar "j")) (EVar "j")) (EVar "stack")) (EBinOp "::" (ETuple (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "i")) (EVar "text")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "i")) (EVar "j")) (EVar "text"))) (EVar "pieces"))) (EVar "True")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (EApp (EVar "not") (EVar "named"))) (EMatch (EApp (EApp (EVar "readCharacter") (EVar "cs")) (EVar "i")) (arm (PCon "Ok" (PTuple PWild (PVar "next"))) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EVar "next")) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False"))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "b"))) (EApp (EVar "not") (EVar "named"))) (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n"))) (EBinOp "==" (EApp (EVar "at") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LChar "'")))) (EMatch (EApp (EApp (EVar "readByteLiteral") (EVar "cs")) (EVar "i")) (arm (PCon "Ok" (PTuple PWild (PVar "next"))) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EVar "next")) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False"))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "True")))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "{"))) (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EApp (EVar "openBrace") (EVar "stack"))) (EVar "pieces")) (EVar "False")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "}"))) (EMatch (EVar "stack") (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False"))) (arm (PCons (PLit (LInt 1)) (PVar "outer")) () (EApp (EApp (EApp (EApp (EVar "scanStr") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "outer")) (EVar "pieces"))) (arm (PCons (PVar "d") (PVar "outer")) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EBinOp "::" (EBinOp "-" (EVar "d") (ELit (LInt 1))) (EVar "outer"))) (EVar "pieces")) (EVar "False")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EApp (EVar "isIdentChar") (EVar "c"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))) (lgb "scanStr" (clause ((PVar "i") (PVar "from") (PVar "stack") (PVar "pieces")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EApp (EVar "finish") (EVar "from")) (EVar "pieces")) (EApp (EApp (EApp (EApp (EApp (EVar "strAt") (EApp (EVar "at") (EVar "i"))) (EVar "i")) (EVar "from")) (EVar "stack")) (EVar "pieces"))))) (lgb "strAt" (clause ((PVar "c") (PVar "i") (PVar "from") (PVar "stack") (PVar "pieces")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n"))) (EBinOp "==" (EApp (EVar "at") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LChar "{")))) (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "from")) (EBinOp "::" (ELit (LInt 1)) (EVar "stack"))) (EVar "pieces")) (EVar "False")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EApp (EApp (EApp (EApp (EVar "scanStr") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "scanStr") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (lgb "identEnd" (clause ((PVar "j")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "j") (EVar "n")) (EBinOp "||" (EApp (EVar "isIdentChar") (EApp (EVar "at") (EVar "j"))) (EBinOp "==" (EApp (EVar "at") (EVar "j")) (ELit (LChar "$"))))) (EApp (EVar "identEnd") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EVar "j"))))) (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)) (EListLit)) (EVar "False"))))
(DTypeSig false "openBrace" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "openBrace" ((PList)) (EListLit))
(DFunDef false "openBrace" ((PCons (PVar "d") (PVar "outer"))) (EBinOp "::" (EBinOp "+" (EVar "d") (ELit (LInt 1))) (EVar "outer")))
(DTypeSig true "declToString" (TyFun (TyCon "Decl") (TyCon "String")))
(DFunDef false "declToString" ((PVar "d")) (EApp (EVar "render") (EApp (EVar "printDecl") (EVar "d"))))
(DTypeSig true "programToString" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "programToString" ((PVar "decls")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "map") (EVar "declLine")) (EVar "decls"))))
(DTypeSig false "declLine" (TyFun (TyCon "Decl") (TyCon "String")))
(DFunDef false "declLine" ((PVar "d")) (EBinOp "++" (EApp (EVar "render") (EApp (EVar "printDecl") (EVar "d"))) (ELit (LString "\n"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Expr" false) (mem "Decl" false))))
(DUse false (UseGroup ("frontend" "lex_literal") ((mem "readCharacter" false) (mem "readByteLiteral" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("support" "char") ((mem "isIdentChar" false))))
(DUse false (UseGroup ("support" "util") ((mem "isEmptyL" false) (mem "dedup" false) (mem "lookupAssoc" false) (mem "reverseL" false))))
(DUse false (UseGroup ("tools" "printer_decl") ((mem "printDecl" false))))
(DUse false (UseGroup ("tools" "printer_doc") ((mem "render" false))))
(DUse false (UseGroup ("tools" "printer_expr") ((mem "printExpr" false) (mem "printDefRhs" false))))
(DUse false (UseGroup ("tools" "printer_precedence") ((mem "precTop" false))))
(DTypeSig true "exprToString" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "exprToString" ((PVar "e")) (EApp (EVar "render") (EApp (EApp (EVar "printExpr") (EVar "precTop")) (EVar "e"))))
(DTypeSig true "exprToLexableString" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "exprToLexableString" ((PVar "e")) (EApp (EVar "spellGenerated") (EApp (EVar "exprToString") (EVar "e"))))
(DTypeSig true "defRhsToLexableString" (TyFun (TyCon "Expr") (TyCon "String")))
(DFunDef false "defRhsToLexableString" ((PVar "e")) (EApp (EVar "spellGenerated") (EApp (EVar "render") (EApp (EVar "printDefRhs") (EVar "e")))))
(DTypeSig false "spellGenerated" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "spellGenerated" ((PVar "text")) (EBlock (DoLet false false (PTuple (PVar "pieces") (PVar "rest")) (EApp (EVar "generatedPieces") (EVar "text"))) (DoLet false false (PVar "names") (EApp (EVar "dedup") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "pieces")))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "names")) (EVar "text") (EBlock (DoLet false false (PVar "spelled") (EApp (EApp (EApp (EVar "spellings") (EApp (EApp (EVar "freshNamePrefix") (ELit (LInt 0))) (EVar "text"))) (ELit (LInt 0))) (EVar "names"))) (DoExpr (EBinOp "++" (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EApp (EVar "spellPiece") (EVar "spelled"))) (EVar "pieces"))) (EVar "rest"))))))))
(DTypeSig false "freshNamePrefix" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "freshNamePrefix" ((PVar "n") (PVar "text")) (EBlock (DoLet false false (PVar "prefix") (EBinOp "++" (EBinOp "++" (ELit (LString "__pt")) (EApp (EVar "$core.display") (EApp (EApp (EVar "S.repeat") (EVar "n")) (ELit (LString "x"))))) (ELit (LString "")))) (DoExpr (EIf (EApp (EApp (EVar "S.contains") (EVar "prefix")) (EVar "text")) (EApp (EApp (EVar "freshNamePrefix") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "text")) (EVar "prefix")))))
(DTypeSig false "spellings" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "spellings" (PWild PWild (PList)) (EListLit))
(DFunDef false "spellings" ((PVar "prefix") (PVar "i") (PCons (PVar "g") (PVar "rest"))) (EBinOp "::" (ETuple (EVar "g") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "prefix"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString "")))) (EApp (EApp (EApp (EVar "spellings") (EVar "prefix")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig false "spellPiece" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyCon "String"))))
(DFunDef false "spellPiece" ((PVar "spelled") (PTuple (PVar "before") (PVar "g"))) (EBinOp "++" (EVar "before") (EApp (EApp (EVar "optionOr") (EVar "g")) (EApp (EApp (EVar "lookupAssoc") (EVar "g")) (EVar "spelled")))))
(DTypeSig false "generatedPieces" (TyFun (TyCon "String") (TyTuple (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String"))))
(DFunDef false "generatedPieces" ((PVar "text")) (ELetGroup ((lgb "cs" (clause () (EApp (EVar "stringToChars") (EVar "text")))) (lgb "n" (clause () (EApp (EVar "arrayLength") (EVar "cs")))) (lgb "at" (clause ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (lgb "finish" (clause ((PVar "from") (PVar "pieces")) (ETuple (EApp (EVar "reverseL") (EVar "pieces")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "n")) (EVar "text"))))) (lgb "scanCode" (clause ((PVar "i") (PVar "from") (PVar "stack") (PVar "pieces") (PVar "named")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EApp (EVar "finish") (EVar "from")) (EVar "pieces")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "codeAt") (EApp (EVar "at") (EVar "i"))) (EVar "i")) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "named"))))) (lgb "codeAt" (clause ((PVar "c") (PVar "i") (PVar "from") (PVar "stack") (PVar "pieces") (PVar "named")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EApp (EApp (EVar "scanStr") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "$"))) (EBlock (DoLet false false (PVar "j") (EApp (EVar "identEnd") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EVar "j")) (EVar "j")) (EVar "stack")) (EBinOp "::" (ETuple (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "i")) (EVar "text")) (EApp (EApp (EApp (EVar "stringSlice") (EVar "i")) (EVar "j")) (EVar "text"))) (EVar "pieces"))) (EVar "True")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "'"))) (EApp (EVar "not") (EVar "named"))) (EMatch (EApp (EApp (EVar "readCharacter") (EVar "cs")) (EVar "i")) (arm (PCon "Ok" (PTuple PWild (PVar "next"))) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EVar "next")) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False"))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False")))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "b"))) (EApp (EVar "not") (EVar "named"))) (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n"))) (EBinOp "==" (EApp (EVar "at") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LChar "'")))) (EMatch (EApp (EApp (EVar "readByteLiteral") (EVar "cs")) (EVar "i")) (arm (PCon "Ok" (PTuple PWild (PVar "next"))) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EVar "next")) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False"))) (arm (PCon "Err" PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "True")))) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "{"))) (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EApp (EVar "openBrace") (EVar "stack"))) (EVar "pieces")) (EVar "False")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "}"))) (EMatch (EVar "stack") (arm (PList) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False"))) (arm (PCons (PLit (LInt 1)) (PVar "outer")) () (EApp (EApp (EApp (EApp (EVar "scanStr") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "outer")) (EVar "pieces"))) (arm (PCons (PVar "d") (PVar "outer")) () (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EBinOp "::" (EBinOp "-" (EVar "d") (ELit (LInt 1))) (EVar "outer"))) (EVar "pieces")) (EVar "False")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EApp (EVar "isIdentChar") (EVar "c"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))))) (lgb "scanStr" (clause ((PVar "i") (PVar "from") (PVar "stack") (PVar "pieces")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EApp (EVar "finish") (EVar "from")) (EVar "pieces")) (EApp (EApp (EApp (EApp (EApp (EVar "strAt") (EApp (EVar "at") (EVar "i"))) (EVar "i")) (EVar "from")) (EVar "stack")) (EVar "pieces"))))) (lgb "strAt" (clause ((PVar "c") (PVar "i") (PVar "from") (PVar "stack") (PVar "pieces")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EBinOp "<" (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EVar "n"))) (EBinOp "==" (EApp (EVar "at") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LChar "{")))) (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "from")) (EBinOp "::" (ELit (LInt 1)) (EVar "stack"))) (EVar "pieces")) (EVar "False")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (EApp (EApp (EApp (EApp (EVar "scanStr") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EVar "False")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "scanStr") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "stack")) (EVar "pieces")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (lgb "identEnd" (clause ((PVar "j")) (EIf (EBinOp "&&" (EBinOp "<" (EVar "j") (EVar "n")) (EBinOp "||" (EApp (EVar "isIdentChar") (EApp (EVar "at") (EVar "j"))) (EBinOp "==" (EApp (EVar "at") (EVar "j")) (ELit (LChar "$"))))) (EApp (EVar "identEnd") (EBinOp "+" (EVar "j") (ELit (LInt 1)))) (EVar "j"))))) (EApp (EApp (EApp (EApp (EApp (EVar "scanCode") (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)) (EListLit)) (EVar "False"))))
(DTypeSig false "openBrace" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "openBrace" ((PList)) (EListLit))
(DFunDef false "openBrace" ((PCons (PVar "d") (PVar "outer"))) (EBinOp "::" (EBinOp "+" (EVar "d") (ELit (LInt 1))) (EVar "outer")))
(DTypeSig true "declToString" (TyFun (TyCon "Decl") (TyCon "String")))
(DFunDef false "declToString" ((PVar "d")) (EApp (EVar "render") (EApp (EVar "printDecl") (EVar "d"))))
(DTypeSig true "programToString" (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyCon "String")))
(DFunDef false "programToString" ((PVar "decls")) (EApp (EVar "stringConcat") (EApp (EApp (EMethodRef "map") (EVar "declLine")) (EVar "decls"))))
(DTypeSig false "declLine" (TyFun (TyCon "Decl") (TyCon "String")))
(DFunDef false "declLine" ((PVar "d")) (EBinOp "++" (EApp (EVar "render") (EApp (EVar "printDecl") (EVar "d"))) (ELit (LString "\n"))))
