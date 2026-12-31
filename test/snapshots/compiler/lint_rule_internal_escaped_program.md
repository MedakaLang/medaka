# META
source_lines=169
stages=DESUGAR,MARK
# SOURCE
-- lint rule rule-escaped-program: a program of several lines that a test file writes as one line with `\n` escapes. Write a `"""` block.

import driver.diagnostics.{Severity(..)}
import frontend.ast.{Decl(..), Expr(..), Lit(..), Loc(..), bareDecl}
import frontend.lexer.{
  Token(..), lineStartsOf, offsetToLineColFast, tokenizeWithOffsetPairs
}
import frontend.parser.{Positions, parseResult}
import list.{head, last}
import string.{
  contains, join, repeat, replaceAll, split, startsWith, stripSuffix
}
import tools.lint_core.{
  Applicability(..), Category(..), FileFacts(..), Finding(..), Fix(..),
  FixEdit(..), Fixability(..), Ratchet(..), Rule, RuleMeta(..), Scope(..),
  StdlibIndex, factLines, memoNew, mkRule
}
import tools.lint_shared.{ruleNameEscapedProgram}
import tools.printer.{exprToString}

export
rule : Rule
rule =
  mkRule
    RuleMeta {
      name = ruleNameEscapedProgram,
      summary =
        "a program of several lines that a test file writes as one line with `\\n` escapes. Prefer a `\"\"\"` block",
      doc =
        "A program in a test is read by people, and its layout is part of its meaning. Written as one line with `\\n` escapes neither its lines nor their indentation can be seen. A `\"\"\"` block drops the line break after its opening quotes and the indentation its lines share, so it can stand at the depth of the code around it.\n\nThe rule reads files that hold a `test`. It reports a string without interpolation whose text is two lines or more, each of them ended, and parses as Medaka. A text that starts or ends with a blank line, starts indented or leaves its last line open, is taken for a piece of a program and is not reported, nor is one with a carriage return. `--fix` writes the block where the block has the same text.\n\nBefore:\n  check \"f x = x\\n\\nmain = f 1\\n\"\nAfter:\n  check \"\"\"\n    f x = x\n\n    main = f 1\n    \"\"\"",
      category = Style,
      scope = Internal,
      ratchet = Gated,
      defaultSeverity = SevWarning,
      fixability = Fixable,
      needs = [],
    }
    ruleEscapedProgram
    None

ruleEscapedProgram : StdlibIndex ->
  String ->
  FileFacts ->
  Positions ->
  List Decl ->
  List Finding
ruleEscapedProgram _ _ facts _ decls
  | any mayHoldProgram (factLines facts) && any isTest decls =
    findingsIn facts.ffSrc
  | otherwise = []

-- Whether a literal on [line] can be one the rule reports: two line breaks at the
-- least, the last of them at its end.  Few files have such a line, and only those
-- are read as tokens.
mayHoldProgram : String -> Bool
mayHoldProgram line = contains "\\n\"" line && length (split "\\n" line) > 2

isTest : Decl -> Bool
isTest decl = match bareDecl decl
  DTest _ _ _ _ => True
  _ => False

findingsIn : String -> List Finding
findingsIn src =
  let (tokens, offsets) = tokenizeWithOffsetPairs src
  go tokens offsets
  where
    starts = lineStartsOf src
    go ((TString text) :: ts) ((start, end) :: os)
      | isEscaped (stringSlice start end src) = match programLines text
        Some rows => findingAt src starts (start, end) text rows :: go ts os
        None => go ts os
    go (_ :: ts) (_ :: os) = go ts os
    go _ _ = []

-- Whether a literal is written between single quotes with a line break escaped.
isEscaped : String -> Bool
isEscaped spelling =
  contains "\\n" spelling
    && stringSlice 0 1 spelling == "\""
    && stringSlice 0 3 spelling /= "\"\"\""

-- The lines of a text that is a program of two or more.  A text that starts or ends
-- with a blank line, starts indented or leaves its last line open is a piece of a
-- program, put between others: a block would show less, or could not hold it.  One
-- with a carriage return is about its bytes.
programLines : String -> Option (List String)
programLines text = do
  rows <- map (split "\n") (stripSuffix "\n" text)
  first <- head rows
  final <- last rows
  guard
    (length rows > 1
      && not (startsBlank first)
      && final /= ""
      && not (contains "\r" text)
      && parses text)
  Some rows

startsBlank : String -> Bool
startsBlank line = line == "" || startsWith " " line

parses : String -> Bool
parses text = match parseResult text
  Ok decls => not (isEmpty decls)
  Err _ => False

findingAt : String ->
  Array Int ->
  (Int, Int) ->
  String ->
  List String ->
  Finding
findingAt src starts (start, end) text rows =
  let (line, col) = offsetToLineColFast starts start
  let (endLine, endCol) = offsetToLineColFast starts end
  let loc = Loc "" line col endLine endCol
  let depth = indentAt src (arrayGetUnsafe (line - 1) starts)
  let margin = if depth == col then depth else depth + 2
  Finding {
    rule = ruleNameEscapedProgram,
    message =
      "a program of \{intToString (length rows)} lines is written on one line with `\\n`; a `\"\"\"` block shows its lines",
    severity = SevWarning,
    loc = Some loc,
    fix = memoNew (_ => blockFix loc margin text rows),
  }

indentAt : String -> Int -> Int
indentAt src lineStart = go lineStart
  where
    go at =
      if stringSlice at (at + 1) src == " " then go (at + 1) else at - lineStart

blockFix : Loc -> Int -> String -> List String -> Option Fix
blockFix loc indent text rows =
  let block = blockOf indent rows
  if readsAs text block then
    Some Fix {
      fixApplicability = Safe,
      fixEdits = [FixEdit loc block],
      fixMessage = "write a `\"\"\"` block",
    }
  else
    None

-- [rows] as a `"""` block whose lines stand at column [indent].
blockOf : Int -> List String -> String
blockOf indent rows =
  let margin = repeat indent " "
  let placed = line => if line == "" then "" else "\{margin}\{escaped line}"
  "\"\"\"\n\{join "\n" (map placed rows)}\n\{margin}\"\"\""

-- [line] as the formatter spells it in a string, but with its quotes as they are
-- where they cannot end the block.
escaped : String -> String
escaped line =
  let quoted = exprToString (ELit (LString line))
  let inner = stringSlice 1 (stringLength quoted - 1) quoted
  if contains "\"\"\"" line then inner else replaceAll "\\\"" "\"" inner

readsAs : String -> String -> Bool
readsAs text block =
  let (tokens, _) = tokenizeWithOffsetPairs "x = \{block}\n"
  any
    (token => match token
      TString value => value == text
      _ => False)
    tokens
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "Lit" true) (mem "Loc" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "lineStartsOf" false) (mem "offsetToLineColFast" false) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" false) (mem "parseResult" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "last" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "join" false) (mem "repeat" false) (mem "replaceAll" false) (mem "split" false) (mem "startsWith" false) (mem "stripSuffix" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fix" true) (mem "FixEdit" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factLines" false) (mem "memoNew" false) (mem "mkRule" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameEscapedProgram" false))))
(DUse false (UseGroup ("tools" "printer") ((mem "exprToString" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameEscapedProgram")) (fa "summary" (ELit (LString "a program of several lines that a test file writes as one line with `\\n` escapes. Prefer a `\"\"\"` block"))) (fa "doc" (ELit (LString "A program in a test is read by people, and its layout is part of its meaning. Written as one line with `\\n` escapes neither its lines nor their indentation can be seen. A `\"\"\"` block drops the line break after its opening quotes and the indentation its lines share, so it can stand at the depth of the code around it.\n\nThe rule reads files that hold a `test`. It reports a string without interpolation whose text is two lines or more, each of them ended, and parses as Medaka. A text that starts or ends with a blank line, starts indented or leaves its last line open, is taken for a piece of a program and is not reported, nor is one with a carriage return. `--fix` writes the block where the block has the same text.\n\nBefore:\n  check \"f x = x\\n\\nmain = f 1\\n\"\nAfter:\n  check \"\"\"\n    f x = x\n\n    main = f 1\n    \"\"\""))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Internal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "Fixable")) (fa "needs" (EListLit))))) (EVar "ruleEscapedProgram")) (EVar "None")))
(DTypeSig false "ruleEscapedProgram" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleEscapedProgram" (PWild PWild (PVar "facts") PWild (PVar "decls")) (EIf (EBinOp "&&" (EApp (EApp (EVar "any") (EVar "mayHoldProgram")) (EApp (EVar "factLines") (EVar "facts"))) (EApp (EApp (EVar "any") (EVar "isTest")) (EVar "decls"))) (EApp (EVar "findingsIn") (EFieldAccess (EVar "facts") "ffSrc")) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mayHoldProgram" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "mayHoldProgram" ((PVar "line")) (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "\\n\""))) (EVar "line")) (EBinOp ">" (EApp (EVar "length") (EApp (EApp (EVar "split") (ELit (LString "\\n"))) (EVar "line"))) (ELit (LInt 2)))))
(DTypeSig false "isTest" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isTest" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTest" PWild PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "findingsIn" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "findingsIn" ((PVar "src")) (ELetGroup ((lgb "starts" (clause () (EApp (EVar "lineStartsOf") (EVar "src")))) (lgb "go" (clause ((PCons (PCon "TString" (PVar "text")) (PVar "ts")) (PCons (PTuple (PVar "start") (PVar "end")) (PVar "os"))) (EIf (EApp (EVar "isEscaped") (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EVar "end")) (EVar "src"))) (EMatch (EApp (EVar "programLines") (EVar "text")) (arm (PCon "Some" (PVar "rows")) () (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "findingAt") (EVar "src")) (EVar "starts")) (ETuple (EVar "start") (EVar "end"))) (EVar "text")) (EVar "rows")) (EApp (EApp (EVar "go") (EVar "ts")) (EVar "os")))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "ts")) (EVar "os")))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons PWild (PVar "ts")) (PCons PWild (PVar "os"))) (EApp (EApp (EVar "go") (EVar "ts")) (EVar "os"))) (clause (PWild PWild) (EListLit)))) (EBlock (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EApp (EApp (EVar "go") (EVar "tokens")) (EVar "offsets"))))))
(DTypeSig false "isEscaped" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isEscaped" ((PVar "spelling")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "\\n"))) (EVar "spelling")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "spelling")) (ELit (LString "\"")))) (EBinOp "/=" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 3))) (EVar "spelling")) (ELit (LString "\"\"\"")))))
(DTypeSig false "programLines" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "programLines" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "map") (EApp (EVar "split") (ELit (LString "\n")))) (EApp (EApp (EVar "stripSuffix") (ELit (LString "\n"))) (EVar "text")))) (ELam ((PVar "rows")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EVar "rows"))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "last") (EVar "rows"))) (ELam ((PVar "final")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "guard") (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "length") (EVar "rows")) (ELit (LInt 1))) (EApp (EVar "not") (EApp (EVar "startsBlank") (EVar "first")))) (EBinOp "/=" (EVar "final") (ELit (LString "")))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\r"))) (EVar "text")))) (EApp (EVar "parses") (EVar "text"))))) (ELam (PWild) (EApp (EVar "Some") (EVar "rows")))))))))))
(DTypeSig false "startsBlank" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsBlank" ((PVar "line")) (EBinOp "||" (EBinOp "==" (EVar "line") (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString " "))) (EVar "line"))))
(DTypeSig false "parses" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "parses" ((PVar "text")) (EMatch (EApp (EVar "parseResult") (EVar "text")) (arm (PCon "Ok" (PVar "decls")) () (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "decls")))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "findingAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Finding")))))))
(DFunDef false "findingAt" ((PVar "src") (PVar "starts") (PTuple (PVar "start") (PVar "end")) (PVar "text") (PVar "rows")) (EBlock (DoLet false false (PTuple (PVar "line") (PVar "col")) (EApp (EApp (EVar "offsetToLineColFast") (EVar "starts")) (EVar "start"))) (DoLet false false (PTuple (PVar "endLine") (PVar "endCol")) (EApp (EApp (EVar "offsetToLineColFast") (EVar "starts")) (EVar "end"))) (DoLet false false (PVar "loc") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (EVar "col")) (EVar "endLine")) (EVar "endCol"))) (DoLet false false (PVar "depth") (EApp (EApp (EVar "indentAt") (EVar "src")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "starts")))) (DoLet false false (PVar "margin") (EIf (EBinOp "==" (EVar "depth") (EVar "col")) (EVar "depth") (EBinOp "+" (EVar "depth") (ELit (LInt 2))))) (DoExpr (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameEscapedProgram")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "a program of ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "length") (EVar "rows"))))) (ELit (LString " lines is written on one line with `\\n`; a `\"\"\"` block shows its lines")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EVar "loc"))) (fa "fix" (EApp (EVar "memoNew") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "blockFix") (EVar "loc")) (EVar "margin")) (EVar "text")) (EVar "rows"))))))))))
(DTypeSig false "indentAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "indentAt" ((PVar "src") (PVar "lineStart")) (ELetGroup ((lgb "go" (clause ((PVar "at")) (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "at")) (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EVar "src")) (ELit (LString " "))) (EApp (EVar "go") (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EBinOp "-" (EVar "at") (EVar "lineStart")))))) (EApp (EVar "go") (EVar "lineStart"))))
(DTypeSig false "blockFix" (TyFun (TyCon "Loc") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Fix")))))))
(DFunDef false "blockFix" ((PVar "loc") (PVar "indent") (PVar "text") (PVar "rows")) (EBlock (DoLet false false (PVar "block") (EApp (EApp (EVar "blockOf") (EVar "indent")) (EVar "rows"))) (DoExpr (EIf (EApp (EApp (EVar "readsAs") (EVar "text")) (EVar "block")) (EApp (EVar "Some") (ERecordCreate "Fix" ((fa "fixApplicability" (EVar "Safe")) (fa "fixEdits" (EListLit (EApp (EApp (EVar "FixEdit") (EVar "loc")) (EVar "block")))) (fa "fixMessage" (ELit (LString "write a `\"\"\"` block")))))) (EVar "None")))))
(DTypeSig false "blockOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "blockOf" ((PVar "indent") (PVar "rows")) (EBlock (DoLet false false (PVar "margin") (EApp (EApp (EVar "repeat") (EVar "indent")) (ELit (LString " ")))) (DoLet false false (PVar "placed") (ELam ((PVar "line")) (EIf (EBinOp "==" (EVar "line") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "margin"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "escaped") (EVar "line")))) (ELit (LString "")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\"\"\"\n")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EVar "placed")) (EVar "rows"))))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "margin"))) (ELit (LString "\"\"\""))))))
(DTypeSig false "escaped" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "escaped" ((PVar "line")) (EBlock (DoLet false false (PVar "quoted") (EApp (EVar "exprToString") (EApp (EVar "ELit") (EApp (EVar "LString") (EVar "line"))))) (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "quoted")) (ELit (LInt 1)))) (EVar "quoted"))) (DoExpr (EIf (EApp (EApp (EVar "contains") (ELit (LString "\"\"\""))) (EVar "line")) (EVar "inner") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "\\\""))) (ELit (LString "\""))) (EVar "inner"))))))
(DTypeSig false "readsAs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "readsAs" ((PVar "text") (PVar "block")) (EBlock (DoLet false false (PTuple (PVar "tokens") PWild) (EApp (EVar "tokenizeWithOffsetPairs") (EBinOp "++" (EBinOp "++" (ELit (LString "x = ")) (EApp (EVar "$core.display") (EVar "block"))) (ELit (LString "\n"))))) (DoExpr (EApp (EApp (EVar "any") (ELam ((PVar "token")) (EMatch (EVar "token") (arm (PCon "TString" (PVar "value")) () (EBinOp "==" (EVar "value") (EVar "text"))) (arm PWild () (EVar "False"))))) (EVar "tokens")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "Severity" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Expr" true) (mem "Lit" true) (mem "Loc" true) (mem "bareDecl" false))))
(DUse false (UseGroup ("frontend" "lexer") ((mem "Token" true) (mem "lineStartsOf" false) (mem "offsetToLineColFast" false) (mem "tokenizeWithOffsetPairs" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "Positions" false) (mem "parseResult" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "last" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "join" false) (mem "repeat" false) (mem "replaceAll" false) (mem "split" false) (mem "startsWith" false) (mem "stripSuffix" false))))
(DUse false (UseGroup ("tools" "lint_core") ((mem "Applicability" true) (mem "Category" true) (mem "FileFacts" true) (mem "Finding" true) (mem "Fix" true) (mem "FixEdit" true) (mem "Fixability" true) (mem "Ratchet" true) (mem "Rule" false) (mem "RuleMeta" true) (mem "Scope" true) (mem "StdlibIndex" false) (mem "factLines" false) (mem "memoNew" false) (mem "mkRule" false))))
(DUse false (UseGroup ("tools" "lint_shared") ((mem "ruleNameEscapedProgram" false))))
(DUse false (UseGroup ("tools" "printer") ((mem "exprToString" false))))
(DTypeSig true "rule" (TyCon "Rule"))
(DFunDef false "rule" () (EApp (EApp (EApp (EVar "mkRule") (ERecordCreate "RuleMeta" ((fa "name" (EVar "ruleNameEscapedProgram")) (fa "summary" (ELit (LString "a program of several lines that a test file writes as one line with `\\n` escapes. Prefer a `\"\"\"` block"))) (fa "doc" (ELit (LString "A program in a test is read by people, and its layout is part of its meaning. Written as one line with `\\n` escapes neither its lines nor their indentation can be seen. A `\"\"\"` block drops the line break after its opening quotes and the indentation its lines share, so it can stand at the depth of the code around it.\n\nThe rule reads files that hold a `test`. It reports a string without interpolation whose text is two lines or more, each of them ended, and parses as Medaka. A text that starts or ends with a blank line, starts indented or leaves its last line open, is taken for a piece of a program and is not reported, nor is one with a carriage return. `--fix` writes the block where the block has the same text.\n\nBefore:\n  check \"f x = x\\n\\nmain = f 1\\n\"\nAfter:\n  check \"\"\"\n    f x = x\n\n    main = f 1\n    \"\"\""))) (fa "category" (EVar "Style")) (fa "scope" (EVar "Internal")) (fa "ratchet" (EVar "Gated")) (fa "defaultSeverity" (EVar "SevWarning")) (fa "fixability" (EVar "Fixable")) (fa "needs" (EListLit))))) (EVar "ruleEscapedProgram")) (EVar "None")))
(DTypeSig false "ruleEscapedProgram" (TyFun (TyCon "StdlibIndex") (TyFun (TyCon "String") (TyFun (TyCon "FileFacts") (TyFun (TyCon "Positions") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyApp (TyCon "List") (TyCon "Finding"))))))))
(DFunDef false "ruleEscapedProgram" (PWild PWild (PVar "facts") PWild (PVar "decls")) (EIf (EBinOp "&&" (EApp (EApp (EDictApp "any") (EVar "mayHoldProgram")) (EApp (EVar "factLines") (EVar "facts"))) (EApp (EApp (EDictApp "any") (EVar "isTest")) (EVar "decls"))) (EApp (EVar "findingsIn") (EFieldAccess (EVar "facts") "ffSrc")) (EIf (EVar "otherwise") (EListLit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "mayHoldProgram" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "mayHoldProgram" ((PVar "line")) (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "\\n\""))) (EVar "line")) (EBinOp ">" (EApp (EMethodRef "length") (EApp (EApp (EVar "split") (ELit (LString "\\n"))) (EVar "line"))) (ELit (LInt 2)))))
(DTypeSig false "isTest" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isTest" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PCon "DTest" PWild PWild PWild PWild) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "findingsIn" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "Finding"))))
(DFunDef false "findingsIn" ((PVar "src")) (ELetGroup ((lgb "starts" (clause () (EApp (EVar "lineStartsOf") (EVar "src")))) (lgb "go" (clause ((PCons (PCon "TString" (PVar "text")) (PVar "ts")) (PCons (PTuple (PVar "start") (PVar "end")) (PVar "os"))) (EIf (EApp (EVar "isEscaped") (EApp (EApp (EApp (EVar "stringSlice") (EVar "start")) (EVar "end")) (EVar "src"))) (EMatch (EApp (EVar "programLines") (EVar "text")) (arm (PCon "Some" (PVar "rows")) () (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EVar "findingAt") (EVar "src")) (EVar "starts")) (ETuple (EVar "start") (EVar "end"))) (EVar "text")) (EVar "rows")) (EApp (EApp (EVar "go") (EVar "ts")) (EVar "os")))) (arm (PCon "None") () (EApp (EApp (EVar "go") (EVar "ts")) (EVar "os")))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons PWild (PVar "ts")) (PCons PWild (PVar "os"))) (EApp (EApp (EVar "go") (EVar "ts")) (EVar "os"))) (clause (PWild PWild) (EListLit)))) (EBlock (DoLet false false (PTuple (PVar "tokens") (PVar "offsets")) (EApp (EVar "tokenizeWithOffsetPairs") (EVar "src"))) (DoExpr (EApp (EApp (EVar "go") (EVar "tokens")) (EVar "offsets"))))))
(DTypeSig false "isEscaped" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isEscaped" ((PVar "spelling")) (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "contains") (ELit (LString "\\n"))) (EVar "spelling")) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "spelling")) (ELit (LString "\"")))) (EBinOp "/=" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 3))) (EVar "spelling")) (ELit (LString "\"\"\"")))))
(DTypeSig false "programLines" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "programLines" ((PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "map") (EApp (EVar "split") (ELit (LString "\n")))) (EApp (EApp (EVar "stripSuffix") (ELit (LString "\n"))) (EVar "text")))) (ELam ((PVar "rows")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EVar "rows"))) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "last") (EVar "rows"))) (ELam ((PVar "final")) (EApp (EApp (EVar "$core.andThen") (EApp (EDictApp "guard") (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EMethodRef "length") (EVar "rows")) (ELit (LInt 1))) (EApp (EVar "not") (EApp (EVar "startsBlank") (EVar "first")))) (EBinOp "/=" (EVar "final") (ELit (LString "")))) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "\r"))) (EVar "text")))) (EApp (EVar "parses") (EVar "text"))))) (ELam (PWild) (EApp (EVar "Some") (EVar "rows")))))))))))
(DTypeSig false "startsBlank" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsBlank" ((PVar "line")) (EBinOp "||" (EBinOp "==" (EVar "line") (ELit (LString ""))) (EApp (EApp (EVar "startsWith") (ELit (LString " "))) (EVar "line"))))
(DTypeSig false "parses" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "parses" ((PVar "text")) (EMatch (EApp (EVar "parseResult") (EVar "text")) (arm (PCon "Ok" (PVar "decls")) () (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "decls")))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig false "findingAt" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Finding")))))))
(DFunDef false "findingAt" ((PVar "src") (PVar "starts") (PTuple (PVar "start") (PVar "end")) (PVar "text") (PVar "rows")) (EBlock (DoLet false false (PTuple (PVar "line") (PVar "col")) (EApp (EApp (EVar "offsetToLineColFast") (EVar "starts")) (EVar "start"))) (DoLet false false (PTuple (PVar "endLine") (PVar "endCol")) (EApp (EApp (EVar "offsetToLineColFast") (EVar "starts")) (EVar "end"))) (DoLet false false (PVar "loc") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (EVar "line")) (EVar "col")) (EVar "endLine")) (EVar "endCol"))) (DoLet false false (PVar "depth") (EApp (EApp (EVar "indentAt") (EVar "src")) (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "-" (EVar "line") (ELit (LInt 1)))) (EVar "starts")))) (DoLet false false (PVar "margin") (EIf (EBinOp "==" (EVar "depth") (EVar "col")) (EVar "depth") (EBinOp "+" (EVar "depth") (ELit (LInt 2))))) (DoExpr (ERecordCreate "Finding" ((fa "rule" (EVar "ruleNameEscapedProgram")) (fa "message" (EBinOp "++" (EBinOp "++" (ELit (LString "a program of ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EMethodRef "length") (EVar "rows"))))) (ELit (LString " lines is written on one line with `\\n`; a `\"\"\"` block shows its lines")))) (fa "severity" (EVar "SevWarning")) (fa "loc" (EApp (EVar "Some") (EVar "loc"))) (fa "fix" (EApp (EVar "memoNew") (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "blockFix") (EVar "loc")) (EVar "margin")) (EVar "text")) (EVar "rows"))))))))))
(DTypeSig false "indentAt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "indentAt" ((PVar "src") (PVar "lineStart")) (ELetGroup ((lgb "go" (clause ((PVar "at")) (EIf (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EVar "at")) (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EVar "src")) (ELit (LString " "))) (EApp (EVar "go") (EBinOp "+" (EVar "at") (ELit (LInt 1)))) (EBinOp "-" (EVar "at") (EVar "lineStart")))))) (EApp (EVar "go") (EVar "lineStart"))))
(DTypeSig false "blockFix" (TyFun (TyCon "Loc") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Fix")))))))
(DFunDef false "blockFix" ((PVar "loc") (PVar "indent") (PVar "text") (PVar "rows")) (EBlock (DoLet false false (PVar "block") (EApp (EApp (EVar "blockOf") (EVar "indent")) (EVar "rows"))) (DoExpr (EIf (EApp (EApp (EVar "readsAs") (EVar "text")) (EVar "block")) (EApp (EVar "Some") (ERecordCreate "Fix" ((fa "fixApplicability" (EVar "Safe")) (fa "fixEdits" (EListLit (EApp (EApp (EVar "FixEdit") (EVar "loc")) (EVar "block")))) (fa "fixMessage" (ELit (LString "write a `\"\"\"` block")))))) (EVar "None")))))
(DTypeSig false "blockOf" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "blockOf" ((PVar "indent") (PVar "rows")) (EBlock (DoLet false false (PVar "margin") (EApp (EApp (EVar "repeat") (EVar "indent")) (ELit (LString " ")))) (DoLet false false (PVar "placed") (ELam ((PVar "line")) (EIf (EBinOp "==" (EVar "line") (ELit (LString ""))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "margin"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "escaped") (EVar "line")))) (ELit (LString "")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "\"\"\"\n")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EVar "placed")) (EVar "rows"))))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "margin"))) (ELit (LString "\"\"\""))))))
(DTypeSig false "escaped" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "escaped" ((PVar "line")) (EBlock (DoLet false false (PVar "quoted") (EApp (EVar "exprToString") (EApp (EVar "ELit") (EApp (EVar "LString") (EVar "line"))))) (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EBinOp "-" (EApp (EVar "stringLength") (EVar "quoted")) (ELit (LInt 1)))) (EVar "quoted"))) (DoExpr (EIf (EApp (EApp (EVar "contains") (ELit (LString "\"\"\""))) (EVar "line")) (EVar "inner") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "\\\""))) (ELit (LString "\""))) (EVar "inner"))))))
(DTypeSig false "readsAs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "readsAs" ((PVar "text") (PVar "block")) (EBlock (DoLet false false (PTuple (PVar "tokens") PWild) (EApp (EVar "tokenizeWithOffsetPairs") (EBinOp "++" (EBinOp "++" (ELit (LString "x = ")) (EApp (EVar "$core.display") (EVar "block"))) (ELit (LString "\n"))))) (DoExpr (EApp (EApp (EDictApp "any") (ELam ((PVar "token")) (EMatch (EVar "token") (arm (PCon "TString" (PVar "value")) () (EBinOp "==" (EVar "value") (EVar "text"))) (arm PWild () (EVar "False"))))) (EVar "tokens")))))
